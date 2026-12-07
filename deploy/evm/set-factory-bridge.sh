#!/usr/bin/env bash
# evm/set-factory-bridge.sh — Change only Pocket1024Factory's bridge
# Sourced by bridge.sh after deploy-factory.sh; do not execute directly.

op_evm_set_factory_bridge() {
  local chain="$1" rpc factory_addr
  local chain_name="${CHAIN_DISPLAY[$chain]}" chain_id="${CHAIN_ID[$chain]}"
  rpc=$(get_rpc "$chain") || return 1
  if [[ -z "$rpc" ]]; then error "RPC not configured for $chain_name"; return 1; fi
  factory_addr=$(read_address ".evm.${chain}.factory")
  if [[ -z "$factory_addr" ]]; then error "Factory not recorded on $chain_name. Deploy first."; return 1; fi
  validate_evm_address "$factory_addr" || return 1
  evm_check_chain_id "$rpc" "$chain_id" || return 1

  local current_bridge admin new_bridge new_admin new_operator default_bridge
  current_bridge=$(evm_read "$rpc" "$factory_addr" "bridge()(address)") || return 1
  # Authorization must use the OLD bridge, even if addresses.json already points at a new one.
  admin=$(_evm_factory_bridge_role "$rpc" "$current_bridge" admin) || return 1
  default_bridge=$(read_address ".evm.${chain}.bridge")
  new_bridge=$(prompt_input "New Bridge1024 address" "${default_bridge:-$current_bridge}" evm_address) || return 0
  new_admin=$(_evm_factory_bridge_role "$rpc" "$new_bridge" admin) || return 1
  new_operator=$(_evm_factory_bridge_role "$rpc" "$new_bridge" operator) || return 1

  print_summary "Set Pocket1024Factory Bridge" \
    "Chain" "$chain_name ($chain_id)" \
    "Factory" "$factory_addr" \
    "Current bridge" "$current_bridge" "New bridge" "$new_bridge" \
    "Authorizing admin" "$admin" \
    "New admin" "$new_admin" "New operator" "$new_operator"
  info "Factory management and recovery permissions immediately follow the new bridge's roles."
  prompt_confirm "Proceed with bridge change?" || return 0

  local tx_hash on_bridge
  tx_hash=$(evm_send_as "$admin" "$rpc" "$factory_addr" "setBridge(address)" "$new_bridge") || return 1
  if [[ -n "$tx_hash" ]]; then
    append_log "[evm/setFactoryBridge] chain=${chain} factory=${factory_addr} previousBridge=${current_bridge} bridge=${new_bridge} tx=${tx_hash}" || return 1
    print_tx_result "$chain" "$tx_hash"
    on_bridge=$(evm_read "$rpc" "$factory_addr" "bridge()(address)") || return 1
    print_verification "Bridge" "${new_bridge,,}" "${on_bridge,,}"
    [[ "${new_bridge,,}" == "${on_bridge,,}" ]] || return 1
  else
    info "Factory bridge change is pending execution by the admin; no change confirmed."
    append_log "[evm/setFactoryBridge] chain=${chain} factory=${factory_addr} previousBridge=${current_bridge} bridge=${new_bridge} status=safe-queued" || return 1
  fi
}
