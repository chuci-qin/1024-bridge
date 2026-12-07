//! SVM 事件轮询模块（三段式流水线的前两段逻辑）
//!
//! - `enumerate_new_signatures`：分页获取桥合约新签名（跳过链上失败 tx），
//!   供 sig enumerator task 使用。
//! - `fetch_and_extract_events`：按单个签名拉取交易日志并解析 Anchor 格式
//!   的 Staked，供 event extractor task 使用。
//!
//! 核心特点：
//! - 分页获取签名（batch_size 控制每页大小），**每轮一直翻到 checkpoint 为止**，
//!   不做总量截断 —— 保证返回列表与 checkpoint 连续、绝不漏签名
//! - 使用 finalized 确认级别，只处理已最终确认的交易
//! - 自动识别 Anchor 的 "Program data:" 日志前缀和事件鉴别器

use anyhow::{Context, Result};
use base64::Engine;
use sha2::{Digest, Sha256};
use solana_client::nonblocking::rpc_client::RpcClient;
use solana_client::rpc_config::RpcTransactionConfig;
use solana_sdk::commitment_config::CommitmentConfig;
use solana_sdk::pubkey::Pubkey;
use solana_sdk::signature::Signature;
use solana_transaction_status::{UiTransactionEncoding, UiTransactionStatusMeta};
use tracing::{debug, warn};

use crate::types::BridgeEventData;

/// 计算 Anchor 事件的鉴别器。
/// Anchor 约定：SHA-256("event:{事件名}") 的前 8 字节。
fn staked_discriminator() -> [u8; 8] {
    let mut hasher = Sha256::new();
    hasher.update("event:Staked");
    let hash = hasher.finalize();
    let mut disc = [0u8; 8];
    disc.copy_from_slice(&hash[..8]);
    disc
}

/// 从 Anchor 程序日志数据中解析 Staked。
///
/// 数据布局：
/// ```text
/// [8B 鉴别器] [Borsh 序列化的 BridgeEventData (176B)]
/// ```
///
/// BridgeEventData 的 Borsh 布局（小端序）：
/// - source_contract: [u8; 32]
/// - target_contract: [u8; 32]
/// - source_chain_id: u64 (8B LE)
/// - target_chain_id: u64
/// - block_height: u64
/// - raw_amount: u64
/// - amount: u64
/// - sender: [u8; 32]
/// - receiver: [u8; 32]
/// - nonce: u64
fn parse_staked_from_data(data: &[u8]) -> Result<BridgeEventData> {
    let disc = staked_discriminator();
    if data.len() < 8 + BridgeEventData::BORSH_LEN {
        anyhow::bail!("Staked 数据太短: {} 字节", data.len());
    }
    // 检查鉴别器是否匹配
    if data[..8] != disc {
        anyhow::bail!("不是 Staked（鉴别器不匹配）");
    }

    // 跳过 8 字节鉴别器，开始逐字段解析
    let body = &data[8..];
    let mut offset = 0;

    let mut source_contract = [0u8; 32];
    source_contract.copy_from_slice(&body[offset..offset + 32]);
    offset += 32;

    let mut target_contract = [0u8; 32];
    target_contract.copy_from_slice(&body[offset..offset + 32]);
    offset += 32;

    // 注意：Borsh/SVM 使用小端序（LE），与 EVM 的大端序（BE）不同
    let source_chain_id = u64::from_le_bytes(body[offset..offset + 8].try_into()?);
    offset += 8;
    let target_chain_id = u64::from_le_bytes(body[offset..offset + 8].try_into()?);
    offset += 8;
    let block_height = u64::from_le_bytes(body[offset..offset + 8].try_into()?);
    offset += 8;
    let raw_amount = u64::from_le_bytes(body[offset..offset + 8].try_into()?);
    offset += 8;
    let amount = u64::from_le_bytes(body[offset..offset + 8].try_into()?);
    offset += 8;

    let mut sender = [0u8; 32];
    sender.copy_from_slice(&body[offset..offset + 32]);
    offset += 32;

    let mut receiver = [0u8; 32];
    receiver.copy_from_slice(&body[offset..offset + 32]);
    offset += 32;

    let nonce = u64::from_le_bytes(body[offset..offset + 8].try_into()?);

    Ok(BridgeEventData {
        source_contract,
        target_contract,
        source_chain_id,
        target_chain_id,
        block_height,
        raw_amount,
        amount,
        sender,
        receiver,
        nonce,
    })
}

/// 只接受桥程序通过 `emit!` 发出的 Staked。`Program data:` 本身不包含来源，
/// 必须按运行时的 invoke / success / failed 日志还原调用栈。
fn extract_events_from_logs(
    logs: &[String],
    program_id: &Pubkey,
    chain_id: u64,
) -> std::result::Result<Vec<BridgeEventData>, &'static str> {
    let b64_engine = base64::engine::general_purpose::STANDARD;
    let mut events = Vec::new();
    // 记录入栈时的事件数，失败时连同成功的子调用事件一起丢弃。
    let mut stack: Vec<(Pubkey, usize)> = Vec::new();

    for (log_index, log_line) in logs.iter().enumerate() {
        if log_line == "Log truncated" {
            return Err("log-truncated");
        }
        if let Some(data_str) = log_line.strip_prefix("Program data: ") {
            let (emitter, _) = stack.last().ok_or("log-stack-malformed")?;
            if emitter != program_id {
                if let Ok(data) = b64_engine.decode(data_str.trim()) {
                    if data.starts_with(&staked_discriminator()) {
                        warn!(
                            alert = "BRIDGE_FOREIGN_STAKED_LOG",
                            chain_id,
                            bridge_program = %program_id,
                            emitter = %emitter,
                            log_index,
                            "非桥程序发出 Staked 格式日志，疑似伪造，已过滤"
                        );
                    }
                }
                continue;
            }
            let data = b64_engine
                .decode(data_str.trim())
                .map_err(|_| "event-data-invalid")?;
            if !data.starts_with(&staked_discriminator()) {
                continue;
            }
            let event = parse_staked_from_data(&data).map_err(|_| "staked-data-invalid")?;
            if event.source_contract != program_id.to_bytes() || event.source_chain_id != chain_id {
                return Err("event-source-mismatch");
            }
            events.push(event);
            continue;
        }

        let Some((id, tail)) = log_line
            .strip_prefix("Program ")
            .and_then(|s| s.split_once(' '))
        else {
            continue;
        };
        // 程序自己的 msg! 行带有 `Program log:` 前缀，不能伪装运行时调用栈。
        let Ok(program) = id.parse::<Pubkey>() else {
            continue;
        };
        if let Some(depth) = tail.strip_prefix("invoke ") {
            let depth = depth
                .strip_prefix('[')
                .and_then(|s| s.strip_suffix(']'))
                .and_then(|s| s.parse::<usize>().ok())
                .ok_or("log-stack-malformed")?;
            if depth != stack.len() + 1 {
                return Err("log-stack-malformed");
            }
            stack.push((program, events.len()));
        } else if tail == "success" || tail.starts_with("failed: ") {
            let (active, event_start) = stack.pop().ok_or("log-stack-malformed")?;
            if active != program {
                return Err("log-stack-malformed");
            }
            if tail != "success" {
                events.truncate(event_start);
            }
        }
    }

    if !stack.is_empty() {
        return Err("log-stack-incomplete");
    }
    Ok(events)
}

/// 获取程序当前最新一条已 finalized 的交易签名。
///
/// 用于首次启动时初始化 checkpoint：把"现在"作为起点，避免历史交易被误重放。
/// 如果程序当前还没有任何交易，返回 `Ok(None)` —— 此时也无需 checkpoint，
/// 后续第一笔交易就是起点。
///
/// 与 `poll_svm_events` 不同，这里只拉一条签名，不拉交易详情，开销很低。
pub async fn head_signature(rpc: &RpcClient, program_id: &Pubkey) -> Result<Option<Signature>> {
    use solana_client::rpc_client::GetConfirmedSignaturesForAddress2Config;

    let config = GetConfirmedSignaturesForAddress2Config {
        before: None,
        until: None,
        limit: Some(1),
        commitment: Some(CommitmentConfig::finalized()),
    };

    let batch = rpc
        .get_signatures_for_address_with_config(program_id, config)
        .await
        .context("getSignaturesForAddress(limit=1) 调用失败")?;

    if batch.is_empty() {
        return Ok(None);
    }

    let sig = batch[0]
        .signature
        .parse::<Signature>()
        .context("解析 head 签名失败")?;
    Ok(Some(sig))
}

/// 枚举从 `until_sig` 之后到当前最新的**全部** finalized 签名。
///
/// 只做分页 `getSignaturesForAddress`，**不调 getTransaction**。
/// 返回按从旧到新排列的签名列表（自动反转 Solana 的新→旧顺序）。
///
/// **不做总量截断**：每轮从链头一路翻页到 `until_sig`（checkpoint）为止。
/// 这是不丢事件的关键 —— 之前的版本一旦积压超过某个上限就 `truncate` 保留
/// 「最新 N 个」，而调用方又把 checkpoint 推进到最新，导致 checkpoint 与旧
/// 积压之间那截签名永久落到 `until` 后面、再也拉不回来（长停机重启 + 高交易
/// 量时静默丢事件）。全量翻页保证返回列表与 checkpoint 连续，绝不留缺口。
///
/// 签名信息（sig-info）本身很轻（仅签名 + slot + err，不含交易体），即便积压
/// 上万，也就是几百次 `batch_size` 分页调用；真正昂贵的 `getTransaction` 由
/// 下游 extractor 按自身节奏从磁盘队列消化，不受此处影响。
///
/// 用于 SVM sig enumerator task：拿到 sig 列表后逐个 `save_new_sig` 写磁盘，
/// 再推进 checkpoint 到最新的 sig。
pub async fn enumerate_new_signatures(
    rpc: &RpcClient,
    program_id: &Pubkey,
    until_sig: Option<&Signature>,
    batch_size: usize,
) -> Result<Vec<Signature>> {
    use solana_client::rpc_client::GetConfirmedSignaturesForAddress2Config;

    let mut all_sig_infos = Vec::new();
    let mut before_cursor: Option<Signature> = None;

    loop {
        let config = GetConfirmedSignaturesForAddress2Config {
            before: before_cursor,
            until: until_sig.copied(),
            limit: Some(batch_size),
            commitment: Some(CommitmentConfig::finalized()),
        };

        let batch = rpc
            .get_signatures_for_address_with_config(program_id, config)
            .await
            .context("getSignaturesForAddress 调用失败")?;

        let batch_len = batch.len();

        if batch.is_empty() {
            break;
        }

        let oldest_sig: Signature = batch
            .last()
            .unwrap()
            .signature
            .parse()
            .context("解析本页最老签名失败")?;

        all_sig_infos.extend(batch);

        // batch 不满一页 → 已翻到 until_sig（或链头），结束。
        if batch_len < batch_size {
            break;
        }

        before_cursor = Some(oldest_sig);

        debug!(
            fetched = all_sig_infos.len(),
            "正在分页获取 getSignaturesForAddress（全量翻到 checkpoint）"
        );
    }

    let mut sigs = Vec::with_capacity(all_sig_infos.len());
    for info in all_sig_infos.iter().rev() {
        if info.err.is_some() {
            continue;
        }
        let sig: Signature = info.signature.parse().context("解析交易签名失败")?;
        sigs.push(sig);
    }
    Ok(sigs)
}

/// 拉取单笔 sig 的交易详情并提取 Staked。
///
/// 三种"拿不到 logs"路径（RPC Err / meta=None / log_messages=None）
/// 按 H0 语义统一返回 `Err`，由调用方决定重试策略。
pub async fn fetch_and_extract_events(
    rpc: &RpcClient,
    sig: &Signature,
    program_id: &Pubkey,
    chain_id: u64,
) -> Result<Vec<BridgeEventData>> {
    let tx_config = RpcTransactionConfig {
        encoding: Some(UiTransactionEncoding::Json),
        commitment: Some(CommitmentConfig::finalized()),
        max_supported_transaction_version: Some(0),
    };

    let tx_response = rpc
        .get_transaction_with_config(sig, tx_config)
        .await
        .with_context(|| format!("getTransaction({sig}) 调用失败"))?;

    let outcome = tracing::warn_span!("svm_event_extraction", tx = %sig)
        .in_scope(|| classify_tx_logs(tx_response.transaction.meta.as_ref(), program_id, chain_id));
    match outcome {
        SigLogsOutcome::Events(events) => {
            for event in &events {
                debug!(
                    nonce = event.nonce,
                    amount = event.amount,
                    tx = %sig,
                    "解析到 SVM Staked"
                );
            }
            Ok(events)
        }
        SigLogsOutcome::Unfetchable(reason) => {
            anyhow::bail!("getTransaction({sig}) 日志无法可信解析: {reason}");
        }
    }
}

/// 单条 SVM 签名经过 `getTransaction` 之后，根据 logs 字段三态判定的下一步动作。
///
/// 三态来源：
/// - `None`：`tx.meta` 整个为 `None`（节点剪枝 / disable-rpc-transaction-history）
/// - `Some(None)`：`tx.meta.log_messages` 为 `None`（部分节点为省带宽裁掉了 logs）
/// - `Some(Some(logs))`：拿到完整 logs，正常解析
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum SigLogsOutcome {
    /// 拿到 logs 并已解析（可能 0 个事件，也属正常路径）
    Events(Vec<BridgeEventData>),
    /// 关键字段缺失或日志无法可信解析，交给调用方重试 / 转死信队列。
    /// 内部的 `&'static str` 用于日志，不参与逻辑判断。
    Unfetchable(&'static str),
}

/// 过滤失败交易，再把 meta / log_messages 缺失或日志解析结果映射为 `SigLogsOutcome`。
///
/// 提取成纯函数主要为了**单测可达**：直接测 `fetch_and_extract_events` 需要
/// mock 整个 `RpcClient`，而这部分判定逻辑才是新加防御代码的核心。
pub(crate) fn classify_tx_logs(
    meta: Option<&UiTransactionStatusMeta>,
    program_id: &Pubkey,
    chain_id: u64,
) -> SigLogsOutcome {
    let Some(meta) = meta else {
        return SigLogsOutcome::Unfetchable("meta-none");
    };
    if meta.err.is_some() {
        return SigLogsOutcome::Events(Vec::new());
    }
    let Some(logs) = Option::<&Vec<String>>::from(meta.log_messages.as_ref()) else {
        return SigLogsOutcome::Unfetchable("log_messages-none");
    };
    match extract_events_from_logs(logs, program_id, chain_id) {
        Ok(events) => SigLogsOutcome::Events(events),
        Err(reason) => SigLogsOutcome::Unfetchable(reason),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bridge_program() -> Pubkey {
        Pubkey::new_from_array([0x01; 32])
    }

    fn event_log(event: &BridgeEventData) -> String {
        let mut data = staked_discriminator().to_vec();
        data.extend(borsh::to_vec(event).unwrap());
        format!(
            "Program data: {}",
            base64::engine::general_purpose::STANDARD.encode(data)
        )
    }

    fn framed(logs: Vec<String>) -> Vec<String> {
        let program = bridge_program();
        let mut framed = vec![format!("Program {program} invoke [1]")];
        framed.extend(logs);
        framed.push(format!("Program {program} success"));
        framed
    }

    fn tx_meta(logs: Option<&Vec<String>>, failed: bool) -> UiTransactionStatusMeta {
        let err = if failed {
            serde_json::json!("AccountNotFound")
        } else {
            serde_json::Value::Null
        };
        serde_json::from_value(serde_json::json!({
            "err": err,
            "status": if failed { serde_json::json!({"Err": err}) } else { serde_json::json!({"Ok": null}) },
            "fee": 0, "preBalances": [], "postBalances": [], "logMessages": logs
        })).unwrap()
    }

    fn classify_logs(logs: Option<Option<&Vec<String>>>) -> SigLogsOutcome {
        let meta = logs.map(|logs| tx_meta(logs, false));
        classify_tx_logs(
            meta.as_ref(),
            &bridge_program(),
            sample_event().source_chain_id,
        )
    }

    fn sample_event() -> BridgeEventData {
        BridgeEventData {
            source_contract: [0x01; 32],
            target_contract: [0x02; 32],
            source_chain_id: 91024,
            target_chain_id: 1,
            block_height: 100,
            raw_amount: 999,
            amount: 999,
            sender: [0x03; 32],
            receiver: [0x04; 32],
            nonce: 5,
        }
    }

    /// 鉴别器是 SHA256("event:Staked")[..8]，与合约 emit 时的 anchor 行为一致。
    #[test]
    fn staked_discriminator_matches_anchor_formula() {
        let mut hasher = Sha256::new();
        hasher.update("event:Staked");
        let expected = &hasher.finalize()[..8];
        let got = staked_discriminator();
        assert_eq!(&got[..], expected);
    }

    /// 把一个 BridgeEventData 用 borsh 序列化再加上鉴别器头，
    /// parse 出来的应该和原始数据完全一致 —— 这条 round-trip
    /// 验证 SVM 端事件解析正确。
    #[test]
    fn parse_staked_borsh_roundtrip() {
        let original = sample_event();
        let body = borsh::to_vec(&original).expect("serialize");
        let mut data = Vec::with_capacity(8 + body.len());
        data.extend_from_slice(&staked_discriminator());
        data.extend_from_slice(&body);

        let parsed = parse_staked_from_data(&data).expect("parse ok");
        assert_eq!(parsed, original);
    }

    /// 鉴别器不匹配 → 返回 Err（而不是误把别的 event 当成 Staked）。
    #[test]
    fn parse_staked_rejects_wrong_discriminator() {
        let body = borsh::to_vec(&sample_event()).unwrap();
        let mut data = Vec::with_capacity(8 + body.len());
        data.extend_from_slice(&[0xff; 8]); // 错的鉴别器
        data.extend_from_slice(&body);
        assert!(parse_staked_from_data(&data).is_err());
    }

    /// 数据不足 8 + BORSH_LEN 字节 → Err，而不是越界 panic。
    #[test]
    fn parse_staked_rejects_short_data() {
        let mut data = vec![0u8; 8 + BridgeEventData::BORSH_LEN - 1];
        data[..8].copy_from_slice(&staked_discriminator());
        assert!(parse_staked_from_data(&data).is_err());
    }

    /// extract_events_from_logs 应能从混合日志里挑出 Staked，忽略其它行。
    #[test]
    fn extract_events_from_logs_filters_out_unrelated_lines() {
        let event = sample_event();
        let logs = framed(vec![
            "Program log: hello".to_string(),
            "Program data: AQ==".to_string(),
            event_log(&event),
            "Program log: end".to_string(),
        ]);
        let parsed =
            extract_events_from_logs(&logs, &bridge_program(), event.source_chain_id).unwrap();
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0], event);
    }

    #[test]
    fn cpi_keeps_bridge_events_and_ignores_caller_callee_and_sibling_forgeries() {
        let bridge = bridge_program();
        let foreign = Pubkey::new_from_array([0xAA; 32]);
        let first = sample_event();
        let mut second = first.clone();
        second.nonce += 1;
        let mut forged = first.clone();
        forged.amount += 1000;
        let logs = vec![
            format!("Program {foreign} invoke [1]"),
            event_log(&forged),
            format!("Program {bridge} invoke [2]"),
            event_log(&first),
            format!("Program {foreign} invoke [3]"),
            event_log(&forged),
            format!("Program {foreign} success"),
            event_log(&second),
            format!("Program {bridge} success"),
            format!("Program log: Program {bridge} invoke [2]\nProgram {bridge} success"),
            "Program log: Log truncated".to_string(),
            event_log(&forged),
            format!("Program {foreign} success"),
            format!("Program {foreign} invoke [1]"),
            event_log(&forged),
            format!("Program {foreign} success"),
        ];
        assert_eq!(
            classify_logs(Some(Some(&logs))),
            SigLogsOutcome::Events(vec![first, second])
        );
    }

    #[test]
    fn failed_call_or_ancestor_discards_its_events_without_losing_siblings() {
        let bridge = bridge_program();
        let caller = Pubkey::new_from_array([0xAA; 32]);
        let outer = Pubkey::new_from_array([0xBB; 32]);
        let kept = sample_event();
        let mut discarded = kept.clone();
        discarded.nonce += 1;
        for parent_fails in [false, true] {
            let failure = "failed: custom program error: 0x1";
            let (bridge_exit, caller_exit) = if parent_fails {
                ("success", failure)
            } else {
                (failure, "success")
            };
            let mut logs = framed(vec![event_log(&kept)]);
            logs.extend([
                format!("Program {outer} invoke [1]"),
                format!("Program {caller} invoke [2]"),
                format!("Program {bridge} invoke [3]"),
                event_log(&discarded),
                format!("Program {bridge} {bridge_exit}"),
                format!("Program {caller} {caller_exit}"),
                format!("Program {outer} success"),
            ]);
            logs.extend(framed(vec![event_log(&kept)]));
            assert_eq!(
                classify_logs(Some(Some(&logs))),
                SigLogsOutcome::Events(vec![kept.clone(), kept.clone()])
            );
        }
    }

    #[test]
    fn failed_transaction_never_produces_events() {
        let logs = framed(vec![event_log(&sample_event())]);
        for logs in [Some(&logs), None] {
            let meta = tx_meta(logs, true);
            assert_eq!(
                classify_tx_logs(Some(&meta), &bridge_program(), 91024),
                SigLogsOutcome::Events(vec![])
            );
        }
    }

    #[test]
    fn malformed_or_incomplete_logs_remain_retryable() {
        let bridge = bridge_program();
        let foreign = Pubkey::new_from_array([0xAA; 32]);
        let mut truncated_after_event = framed(vec![event_log(&sample_event())]);
        truncated_after_event.push("Log truncated".to_string());
        for logs in [
            vec!["Log truncated".to_string()],
            truncated_after_event,
            vec![event_log(&sample_event())],
            vec![
                format!("Program {bridge} invoke [1]"),
                event_log(&sample_event()),
            ],
            vec![format!("Program {bridge} invoke [2]")],
            vec![format!("Program {bridge} invoke [invalid]")],
            vec![
                format!("Program {bridge} invoke [1]"),
                format!("Program {foreign} success"),
            ],
            vec![format!("Program {bridge} success")],
            framed(vec!["Program data: invalid-base64!".to_string()]),
            framed(vec![format!(
                "Program data: {}",
                base64::engine::general_purpose::STANDARD.encode(staked_discriminator())
            )]),
        ] {
            assert!(
                matches!(
                    classify_logs(Some(Some(&logs))),
                    SigLogsOutcome::Unfetchable(_)
                ),
                "{logs:?}"
            );
        }
    }

    #[test]
    fn bridge_event_must_match_configured_source() {
        let event = sample_event();
        let mut wrong_chain = event.clone();
        wrong_chain.source_chain_id += 1;
        let mut wrong_program = event.clone();
        wrong_program.source_contract = [0xAA; 32];
        for invalid in [wrong_chain, wrong_program] {
            let logs = framed(vec![event_log(&event), event_log(&invalid)]);
            assert_eq!(
                classify_logs(Some(Some(&logs))),
                SigLogsOutcome::Unfetchable("event-source-mismatch")
            );
        }
    }

    // ─────────────────────────────────────────────────────────────────────
    // C2 修复：classify_tx_logs 三态判定
    // 防御性单测，确保任意一条新增的失败子情形不会被误归为 Events，
    // 否则就会再次出现"checkpoint 跨过失败 sig，事件静默丢失"的问题。
    // ─────────────────────────────────────────────────────────────────────

    /// `meta == None`（节点剪枝 transaction history） → 必须返回 Unfetchable，
    /// 调用方据此**不推进 checkpoint**。
    #[test]
    fn classify_tx_logs_meta_none_is_unfetchable() {
        match classify_logs(None) {
            SigLogsOutcome::Unfetchable(reason) => assert_eq!(reason, "meta-none"),
            other => panic!("expected Unfetchable(meta-none), got {other:?}"),
        }
    }

    /// `meta` 存在但 `log_messages == None`（节点裁掉 logs） → 必须返回 Unfetchable。
    #[test]
    fn classify_tx_logs_log_messages_none_is_unfetchable() {
        match classify_logs(Some(None)) {
            SigLogsOutcome::Unfetchable(reason) => assert_eq!(reason, "log_messages-none"),
            other => panic!("expected Unfetchable(log_messages-none), got {other:?}"),
        }
    }

    /// `logs == Some(vec![])` 是合法 case（虽然桥合约 tx 实际不会出现），
    /// 必须走 Events 路径，**不能**误判为 Unfetchable，否则会卡死 checkpoint。
    #[test]
    fn classify_tx_logs_empty_logs_is_events_not_unfetchable() {
        let empty: Vec<String> = vec![];
        match classify_logs(Some(Some(&empty))) {
            SigLogsOutcome::Events(events) => assert!(events.is_empty()),
            other => panic!("expected Events([]), got {other:?}"),
        }
    }

    /// 拿到完整 logs 且其中含 Staked → Events(events)。
    #[test]
    fn classify_tx_logs_with_staked_returns_events() {
        let event = sample_event();
        let logs = framed(vec![event_log(&event)]);
        match classify_logs(Some(Some(&logs))) {
            SigLogsOutcome::Events(events) => {
                assert_eq!(events.len(), 1);
                assert_eq!(events[0], event);
            }
            other => panic!("expected Events([event]), got {other:?}"),
        }
    }

    /// 拿到完整 logs 但里面没 Staked（只有无关的 Anchor boilerplate） → Events([])。
    /// 这是常见 case：调桥合约的 init / configure / pause 等指令不发 Staked。
    #[test]
    fn classify_tx_logs_unrelated_logs_returns_empty_events() {
        let logs = framed(vec!["Program log: configure complete".to_string()]);
        match classify_logs(Some(Some(&logs))) {
            SigLogsOutcome::Events(events) => assert!(events.is_empty()),
            other => panic!("expected Events([]), got {other:?}"),
        }
    }
}
