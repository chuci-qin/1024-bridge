//! SVM `Staked` 事件的链上状态佐证（#1133 / BUG-CHAIN-009）
//!
//! 链上 `confirm_event` 的所有校验字段都取自中继器上报的 event_data 本身——
//! **中继器就是预言机**。日志归属（`log_attribution`）挡住了"别的程序打的日志"，
//! 这里再加一道与日志完全独立的证据：
//!
//! 桥合约每笔 `stake` 都 `init` 一个 `StakeRecord` PDA
//! （seeds = `["stake_record", nonce.to_le_bytes()]`），写入
//! `owner = user`、`amount = actual_amount`（= 事件的 `raw_amount`），
//! hub 形态还写 `target_chain_id`。这个账户只能由桥程序创建和写入——
//! 攻击者既无法在该地址建账户，也无法让它归属桥程序。
//!
//! 所以对每个待中继的 `Staked`，要求：
//! - PDA 存在，且 `owner` 程序 == 桥程序；
//! - Anchor 账户判别符 == `StakeRecord`；
//! - `owner == event.sender`、`amount == event.raw_amount`
//!   （hub：另要求 `target_chain_id == event.target_chain_id`）；
//! - 未退款、未发起退款（发起退款意味着运营方已决定在源链退回，
//!   再去目标链解锁就是双花）。
//!
//! 任何一条不满足 → 不中继（由调用方转 DLQ 人工核查）。

use anyhow::{bail, Context, Result};
use sha2::{Digest, Sha256};
use solana_client::nonblocking::rpc_client::RpcClient;
use solana_sdk::commitment_config::CommitmentConfig;
use solana_sdk::pubkey::Pubkey;
use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

use crate::types::{BridgeEventData, SvmProgramKind};

/// `StakeRecord` PDA 地址（hub / leaf 相同 seeds）。
pub fn stake_record_pda(program_id: &Pubkey, nonce: u64) -> Pubkey {
    Pubkey::find_program_address(&[b"stake_record", nonce.to_le_bytes().as_ref()], program_id).0
}

fn stake_record_account_disc() -> [u8; 8] {
    let h = Sha256::digest(b"account:StakeRecord");
    let mut out = [0u8; 8];
    out.copy_from_slice(&h[..8]);
    out
}

/// 链上 `StakeRecord` 的解码结果（hub 多一个 `target_chain_id`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StakeRecord {
    pub owner: [u8; 32],
    pub amount: u64,
    pub target_chain_id: Option<u64>,
    pub refunded: bool,
    pub refund_initiated_at: u64,
}

fn read_u64(data: &[u8], at: usize) -> Result<u64> {
    let bytes: [u8; 8] = data
        .get(at..at + 8)
        .context("StakeRecord 数据过短")?
        .try_into()
        .expect("slice len 8");
    Ok(u64::from_le_bytes(bytes))
}

/// 按程序形态解码 `StakeRecord` 账户数据（含 8B Anchor 判别符）。
///
/// hub：disc | owner 32 | amount 8 | target_chain_id 8 | refunded 1 | refund_initiated_at 8
/// leaf：disc | owner 32 | amount 8 | refunded 1 | refund_initiated_at 8
pub fn parse_stake_record(kind: SvmProgramKind, data: &[u8]) -> Result<StakeRecord> {
    if data.len() < 8 || data[..8] != stake_record_account_disc() {
        bail!("账户判别符不是 StakeRecord");
    }
    let mut owner = [0u8; 32];
    owner.copy_from_slice(data.get(8..40).context("StakeRecord 数据过短")?);
    let amount = read_u64(data, 40)?;
    let (target_chain_id, flag_at) = match kind {
        SvmProgramKind::Hub => (Some(read_u64(data, 48)?), 56),
        SvmProgramKind::Leaf => (None, 48),
    };
    let refunded = match data.get(flag_at).context("StakeRecord 数据过短")? {
        0 => false,
        1 => true,
        other => bail!("StakeRecord.refunded 非法取值 {other}"),
    };
    let refund_initiated_at = read_u64(data, flag_at + 1)?;
    Ok(StakeRecord {
        owner,
        amount,
        target_chain_id,
        refunded,
        refund_initiated_at,
    })
}

/// 纯函数：账户（归属程序 + 数据）是否佐证了这条 `Staked`。
pub fn check_stake_record(
    kind: SvmProgramKind,
    program_id: &Pubkey,
    account_owner: &Pubkey,
    data: &[u8],
    ev: &BridgeEventData,
) -> Result<()> {
    if account_owner != program_id {
        bail!("StakeRecord 归属程序 {account_owner} ≠ 桥程序 {program_id}");
    }
    let rec = parse_stake_record(kind, data)?;
    if rec.owner != ev.sender {
        bail!(
            "StakeRecord.owner {} ≠ 事件 sender {}",
            Pubkey::new_from_array(rec.owner),
            Pubkey::new_from_array(ev.sender)
        );
    }
    if rec.amount != ev.raw_amount {
        bail!(
            "StakeRecord.amount {} ≠ 事件 raw_amount {}",
            rec.amount,
            ev.raw_amount
        );
    }
    if ev.amount > ev.raw_amount {
        bail!("事件 amount {} > raw_amount {}", ev.amount, ev.raw_amount);
    }
    if let Some(target) = rec.target_chain_id {
        if target != ev.target_chain_id {
            bail!(
                "StakeRecord.target_chain_id {target} ≠ 事件 target_chain_id {}",
                ev.target_chain_id
            );
        }
    }
    if rec.refunded || rec.refund_initiated_at != 0 {
        bail!(
            "StakeRecord 已退款/已发起退款（refunded={}, refund_initiated_at={}），不得再中继",
            rec.refunded,
            rec.refund_initiated_at
        );
    }
    Ok(())
}

/// 读 finalized 的 `StakeRecord` 并核对事件。
///
/// PDA 不存在 → Err：交易本身已 finalized，账户必然已在；读不到只可能是
/// RPC 滞后（重试可恢复）或事件是伪造的（重试到 DLQ 由人核查）。
pub async fn verify_staked_against_chain(
    rpc: &RpcClient,
    kind: SvmProgramKind,
    program_id: &Pubkey,
    ev: &BridgeEventData,
) -> Result<()> {
    let pda = stake_record_pda(program_id, ev.nonce);
    let account = rpc
        .get_account_with_commitment(&pda, CommitmentConfig::finalized())
        .await
        .with_context(|| format!("读取 StakeRecord {pda} 失败"))?
        .value
        .with_context(|| format!("StakeRecord {pda}（nonce={}）不存在", ev.nonce))?;
    check_stake_record(kind, program_id, &account.owner, &account.data, ev)
        .with_context(|| format!("StakeRecord {pda}（nonce={}）与事件不符", ev.nonce))
}

// ═══════════════════════════════════════════════════════════════════════
// 投票前复核（#1133 第四道闸）
// ═══════════════════════════════════════════════════════════════════════
//
// 提取阶段的佐证只覆盖"新二进制提取出来的事件"。两种情况它管不到：
// 1. 升级那一刻磁盘上已有的 pending 事件文件 —— 它们是旧解析器（不看日志
//    归属）落的盘，新二进制若直接照投，等于替旧漏洞把票投完；
// 2. 提取与投票之间隔着重试 / 排队，期间运营方可能已对这笔 stake 发起退款
//    （`refund_initiated_at != 0`），此时再去目标链解锁就是双花。
//
// 所以在**每次首次广播 confirm_event 之前**，按事件自报的 source_chain_id
// 再读一次 finalized 的 `StakeRecord`。读不到 / 不符 / 来源链不认识 → 不投票，
// 事件文件保留，告警 `BRIDGE_VOTE_BLOCKED_SOURCE_UNPROVEN`，由人核查。

/// 一条 SVM 源链的佐证入口。故意不实现 `Debug`：`rpc_url` 可能带凭证。
#[derive(Clone)]
pub struct SvmSourceEntry {
    pub rpc_url: String,
    pub program_id: Pubkey,
    pub kind: SvmProgramKind,
}

/// 本 relayer 认识的全部源链：SVM 源必须过 `StakeRecord` 佐证，
/// EVM 源由 `eth_getLogs` 的合约地址过滤保证归属，无需佐证。
#[derive(Clone, Default)]
pub struct SourceGate {
    pub svm: HashMap<u64, SvmSourceEntry>,
    pub evm: HashSet<u64>,
}

impl SourceGate {
    /// 纯函数：这条事件投票前需要找谁佐证。
    ///
    /// - `Ok(Some(entry))`：SVM 源，须读 `entry` 上的 `StakeRecord`；
    /// - `Ok(None)`：EVM 源，无需佐证；
    /// - `Err`：来源链不认识，或自报的 `source_contract` 不是该链的桥程序 —— 不投票。
    pub fn classify(&self, ev: &BridgeEventData) -> Result<Option<&SvmSourceEntry>> {
        if let Some(entry) = self.svm.get(&ev.source_chain_id) {
            if ev.source_contract != entry.program_id.to_bytes() {
                bail!(
                    "事件 source_contract {} ≠ 源链 {} 的桥程序 {}",
                    Pubkey::new_from_array(ev.source_contract),
                    ev.source_chain_id,
                    entry.program_id
                );
            }
            return Ok(Some(entry));
        }
        if self.evm.contains(&ev.source_chain_id) {
            return Ok(None);
        }
        bail!(
            "事件 source_chain_id {} 不在本 relayer 的已知链内",
            ev.source_chain_id
        )
    }
}

static SOURCE_GATE: OnceLock<SourceGate> = OnceLock::new();

/// 启动时安装一次（endpoints 构造完之后、任何 submitter 启动之前）。
pub fn install_source_gate(gate: SourceGate) -> Result<()> {
    if SOURCE_GATE.set(gate).is_err() {
        bail!("SourceGate 已安装过，拒绝重复安装");
    }
    Ok(())
}

/// 首次广播 confirm_event 之前调用。未安装闸 → Err（fail closed）。
pub async fn verify_source_before_vote(ev: &BridgeEventData) -> Result<()> {
    let gate = SOURCE_GATE
        .get()
        .context("SourceGate 未安装，无法在投票前佐证来源")?;
    let Some(entry) = gate.classify(ev)? else {
        return Ok(());
    };
    let rpc = RpcClient::new_with_commitment(entry.rpc_url.clone(), CommitmentConfig::finalized());
    verify_staked_against_chain(&rpc, entry.kind, &entry.program_id, ev).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn program() -> Pubkey {
        Pubkey::new_from_array([0xB1; 32])
    }

    fn event() -> BridgeEventData {
        BridgeEventData {
            source_contract: program().to_bytes(),
            target_contract: [0x02; 32],
            source_chain_id: 91026,
            target_chain_id: 11155111,
            block_height: 100,
            raw_amount: 5_000_000,
            amount: 4_800_000,
            sender: [0x33; 32],
            receiver: [0x44; 32],
            nonce: 9,
        }
    }

    fn record_bytes(kind: SvmProgramKind, owner: [u8; 32], amount: u64, target: u64) -> Vec<u8> {
        let mut d = stake_record_account_disc().to_vec();
        d.extend_from_slice(&owner);
        d.extend_from_slice(&amount.to_le_bytes());
        if kind == SvmProgramKind::Hub {
            d.extend_from_slice(&target.to_le_bytes());
        }
        d.push(0);
        d.extend_from_slice(&0u64.to_le_bytes());
        d
    }

    #[test]
    fn hub_record_matching_event_passes() {
        let ev = event();
        let d = record_bytes(
            SvmProgramKind::Hub,
            ev.sender,
            ev.raw_amount,
            ev.target_chain_id,
        );
        assert_eq!(d.len(), 65, "hub StakeRecord::LEN");
        check_stake_record(SvmProgramKind::Hub, &program(), &program(), &d, &ev).unwrap();
    }

    #[test]
    fn leaf_record_matching_event_passes() {
        let ev = event();
        let d = record_bytes(SvmProgramKind::Leaf, ev.sender, ev.raw_amount, 0);
        assert_eq!(d.len(), 57, "leaf StakeRecord::LEN");
        check_stake_record(SvmProgramKind::Leaf, &program(), &program(), &d, &ev).unwrap();
    }

    #[test]
    fn account_not_owned_by_bridge_is_rejected() {
        let ev = event();
        let d = record_bytes(
            SvmProgramKind::Hub,
            ev.sender,
            ev.raw_amount,
            ev.target_chain_id,
        );
        let other = Pubkey::new_from_array([0xEE; 32]);
        assert!(check_stake_record(SvmProgramKind::Hub, &program(), &other, &d, &ev).is_err());
    }

    #[test]
    fn inflated_amount_is_rejected() {
        let mut ev = event();
        let d = record_bytes(
            SvmProgramKind::Hub,
            ev.sender,
            ev.raw_amount,
            ev.target_chain_id,
        );
        ev.raw_amount *= 1000;
        assert!(check_stake_record(SvmProgramKind::Hub, &program(), &program(), &d, &ev).is_err());
    }

    #[test]
    fn net_amount_above_raw_is_rejected() {
        let mut ev = event();
        let d = record_bytes(
            SvmProgramKind::Hub,
            ev.sender,
            ev.raw_amount,
            ev.target_chain_id,
        );
        ev.amount = ev.raw_amount + 1;
        assert!(check_stake_record(SvmProgramKind::Hub, &program(), &program(), &d, &ev).is_err());
    }

    #[test]
    fn different_sender_is_rejected() {
        let ev = event();
        let d = record_bytes(
            SvmProgramKind::Hub,
            [0x99; 32],
            ev.raw_amount,
            ev.target_chain_id,
        );
        assert!(check_stake_record(SvmProgramKind::Hub, &program(), &program(), &d, &ev).is_err());
    }

    #[test]
    fn redirected_target_chain_is_rejected_on_hub() {
        let ev = event();
        let d = record_bytes(SvmProgramKind::Hub, ev.sender, ev.raw_amount, 84532);
        assert!(check_stake_record(SvmProgramKind::Hub, &program(), &program(), &d, &ev).is_err());
    }

    #[test]
    fn refunded_or_refund_pending_is_rejected() {
        let ev = event();
        let mut d = record_bytes(SvmProgramKind::Leaf, ev.sender, ev.raw_amount, 0);
        d[48] = 1; // refunded
        assert!(check_stake_record(SvmProgramKind::Leaf, &program(), &program(), &d, &ev).is_err());

        let mut d = record_bytes(SvmProgramKind::Leaf, ev.sender, ev.raw_amount, 0);
        d[49..57].copy_from_slice(&1_700_000_000u64.to_le_bytes());
        assert!(check_stake_record(SvmProgramKind::Leaf, &program(), &program(), &d, &ev).is_err());
    }

    #[test]
    fn wrong_discriminator_is_rejected() {
        let ev = event();
        let mut d = record_bytes(
            SvmProgramKind::Hub,
            ev.sender,
            ev.raw_amount,
            ev.target_chain_id,
        );
        d[0] ^= 0xFF;
        assert!(check_stake_record(SvmProgramKind::Hub, &program(), &program(), &d, &ev).is_err());
    }

    // ── 投票前复核：来源分类 ────────────────────────────────────────────

    fn gate() -> SourceGate {
        let mut g = SourceGate::default();
        g.svm.insert(
            91026,
            SvmSourceEntry {
                rpc_url: "http://127.0.0.1:1".to_string(),
                program_id: program(),
                kind: SvmProgramKind::Hub,
            },
        );
        g.evm.insert(11155111);
        g
    }

    #[test]
    fn svm_source_event_requires_stake_record_proof() {
        let g = gate();
        let entry = g.classify(&event()).unwrap().expect("SVM 源必须佐证");
        assert_eq!(entry.program_id, program());
        assert_eq!(entry.kind, SvmProgramKind::Hub);
    }

    #[test]
    fn evm_source_event_needs_no_stake_record() {
        let mut ev = event();
        ev.source_chain_id = 11155111;
        ev.source_contract = [0x05; 32];
        assert!(gate().classify(&ev).unwrap().is_none());
    }

    /// 旧解析器落盘的伪造事件：自报 SVM 源链，但 source_contract 不是该链的桥程序。
    #[test]
    fn svm_source_with_foreign_contract_is_never_voted() {
        let mut ev = event();
        ev.source_contract = [0x77; 32];
        assert!(gate().classify(&ev).is_err());
    }

    #[test]
    fn unknown_source_chain_is_never_voted() {
        let mut ev = event();
        ev.source_chain_id = 424242;
        assert!(gate().classify(&ev).is_err());
    }

    /// 闸没装（或被绕过初始化）时必须拒绝，而不是放行。
    #[tokio::test]
    async fn vote_gate_fails_closed_for_unproven_svm_source() {
        // 进程内其它测试可能已安装闸；两种情况下这条事件都不可能通过：
        // 未安装 → Err；已安装 → 127.0.0.1:1 上读不到 StakeRecord → Err。
        let _ = install_source_gate(gate());
        assert!(verify_source_before_vote(&event()).await.is_err());
    }
}
