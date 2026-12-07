#!/usr/bin/env bash
# evm/configure-factory.sh — Update receiver and minSweepAmount together
# Sourced by bridge.sh after deploy-factory.sh; do not execute directly.

op_evm_configure_factory() {
  local chain="$1" rpc factory_addr
  local chain_name="${CHAIN_DISPLAY[$chain]}" chain_id="${CHAIN_ID[$chain]}"
  rpc=$(get_rpc "$chain") || return 1
  if [[ -z "$rpc" ]]; then error "RPC not configured for $chain_name"; return 1; fi
  factory_addr=$(read_address ".evm.${chain}.factory")
  if [[ -z "$factory_addr" ]]; then error "Factory not recorded on $chain_name. Deploy first."; return 1; fi
  validate_evm_address "$factory_addr" || return 1
  evm_check_chain_id "$rpc" "$chain_id" || return 1

  local bridge_addr admin current_receiver current_min receiver min_amount
  bridge_addr=$(evm_read "$rpc" "$factory_addr" "bridge()(address)") || return 1
  admin=$(_evm_factory_bridge_role "$rpc" "$bridge_addr" admin) || return 1
  current_receiver=$(evm_read "$rpc" "$factory_addr" "receiver()(bytes32)") || return 1
  current_min=$(evm_read "$rpc" "$factory_addr" "minSweepAmount()(uint64)") || return 1

  receiver=$(prompt_input "Destination business receiver (bytes32)" "$current_receiver" nonzero_bytes32) || return 0
  min_amount=$(prompt_input "Minimum sweep amount (raw USDC; 1000000 = 1 USDC)" "$current_min" positive_uint64) || return 0
  print_summary "Configure Pocket1024Factory" \
    "Chain" "$chain_name ($chain_id)" \
    "Factory" "$factory_addr" \
    "Current bridge" "$bridge_addr" \
    "Admin (from bridge)" "$admin" \
    "Receiver (old)" "$current_receiver" "Receiver (new)" "$receiver" \
    "Min sweep (old)" "$current_min" "Min sweep (new)" "$min_amount"
  prompt_confirm "Proceed with configuration?" || return 0

  # Factory configuration is immediate; bridge pause/timelock do not apply.
  local tx_hash
  tx_hash=$(evm_send_as "$admin" "$rpc" "$factory_addr" \
    "configure(bytes32,uint64)" "$receiver" "$min_amount") || return 1
  if [[ -n "$tx_hash" ]]; then
    append_log "[evm/configureFactory] chain=${chain} factory=${factory_addr} receiver=${receiver} minSweepAmount=${min_amount} tx=${tx_hash}" || return 1
    print_tx_result "$chain" "$tx_hash"
    _evm_factory_verify_config "$rpc" "$factory_addr" "$receiver" "$min_amount" || return 1
  else
    info "Factory configuration is pending execution by the admin; no change confirmed."
    append_log "[evm/configureFactory] chain=${chain} factory=${factory_addr} receiver=${receiver} minSweepAmount=${min_amount} status=safe-queued" || return 1
  fi
}
