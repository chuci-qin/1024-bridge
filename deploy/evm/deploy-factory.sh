#!/usr/bin/env bash
# evm/deploy-factory.sh — Deploy Pocket1024Factory and its Pocket implementation
# Sourced by bridge.sh; do not execute directly.

# Shared by the three factory operations. Roles always come from the live bridge.
_evm_factory_bridge_role() {
  local rpc="$1" bridge_addr="$2" role="$3" value
  validate_evm_address "$bridge_addr" || return 1
  value=$(evm_read "$rpc" "$bridge_addr" "${role}()(address)") || {
    error "Cannot read ${role} from bridge ${bridge_addr}"; return 1;
  }
  if [[ ! "$value" =~ ^0x[0-9a-fA-F]{40}$ || "$value" =~ ^0x0{40}$ ]]; then
    error "Invalid ${role} on bridge ${bridge_addr}"; return 1
  fi
  echo "$value"
}

_evm_factory_verify_config() {
  local rpc="$1" factory_addr="$2" receiver="$3" min_amount="$4"
  local on_receiver on_min_amount
  on_receiver=$(evm_read "$rpc" "$factory_addr" "receiver()(bytes32)") || return 1
  on_min_amount=$(evm_read "$rpc" "$factory_addr" "minSweepAmount()(uint64)") || return 1
  print_verification "Receiver" "${receiver,,}" "${on_receiver,,}"
  print_verification "Min sweep (raw)" "$min_amount" "$on_min_amount"
  [[ "${receiver,,}" == "${on_receiver,,}" && "$min_amount" == "$on_min_amount" ]]
}

op_evm_deploy_factory() {
  local chain="$1" rpc
  local chain_name="${CHAIN_DISPLAY[$chain]}" chain_id="${CHAIN_ID[$chain]}"
  rpc=$(get_rpc "$chain") || return 1
  if [[ -z "$rpc" ]]; then error "RPC not configured for $chain_name"; return 1; fi
  evm_check_chain_id "$rpc" "$chain_id" || return 1
  evm_check_balance "$rpc" || return 1

  local previous_factory bridge_addr admin operator receiver default_receiver min_amount
  previous_factory=$(read_address ".evm.${chain}.factory")
  if [[ -n "$previous_factory" ]]; then
    warn "Factory already recorded: $previous_factory. Redeploying changes users' Pocket addresses."
  fi
  bridge_addr=$(prompt_input "Bridge1024 address" "$(read_address ".evm.${chain}.bridge")" evm_address) || return 0
  admin=$(_evm_factory_bridge_role "$rpc" "$bridge_addr" admin) || return 1
  operator=$(_evm_factory_bridge_role "$rpc" "$bridge_addr" operator) || return 1
  default_receiver=$(read_address '."1024".deposit_receiver')
  receiver=$(prompt_input "Destination business receiver (bytes32, 0x + 64 hex digits)" "$default_receiver" nonzero_bytes32) || return 0
  min_amount=$(prompt_input "Minimum sweep amount (raw USDC; 1000000 = 1 USDC)" "" positive_uint64) || return 0

  print_summary "Deploy Pocket1024Factory" \
    "Chain" "$chain_name ($chain_id)" \
    "Bridge" "$bridge_addr" \
    "Admin (from bridge)" "$admin" \
    "Operator (from bridge)" "$operator" \
    "Receiver" "$receiver" \
    "Min sweep (raw)" "$min_amount"
  prompt_confirm "Proceed with deployment?" || return 0

  local sign_flags output factory_addr tx_hash
  sign_flags=$(evm_sign_flags) || return 1
  info "Deploying Pocket1024Factory (includes its Pocket implementation)..."
  # shellcheck disable=SC2086
  if ! output=$(forge create \
    --root "$PROJECT_ROOT/contracts/evm" --rpc-url "$rpc" --broadcast --json \
    $sign_flags "src/Pocket1024Factory.sol:Pocket1024Factory" \
    --constructor-args "$bridge_addr" "$receiver" "$min_amount" 2>&1); then
    error "Factory deployment failed. Check the deployer's receipts before retrying."
    return 1
  fi
  factory_addr=$(jq -r '.deployedTo // empty' <<< "$output" 2>/dev/null) || return 1
  tx_hash=$(jq -r '.transactionHash // empty' <<< "$output" 2>/dev/null) || return 1
  if [[ ! "$factory_addr" =~ ^0x[0-9a-fA-F]{40}$ || ! "$tx_hash" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
    error "Unexpected deployment result. Check the deployer's receipts before retrying."
    return 1
  fi

  success "Pocket1024Factory deployed to: $factory_addr"
  print_tx_result "$chain" "$tx_hash"
  # Save the successful deployment before readback, so an RPC outage cannot lose its address.
  write_address ".evm.${chain}.factory" "$factory_addr" || return 1
  append_log "[evm/deployFactory] chain=${chain} factory=${factory_addr} bridge=${bridge_addr} receiver=${receiver} minSweepAmount=${min_amount} tx=${tx_hash}" || return 1

  local on_bridge implementation
  on_bridge=$(evm_read "$rpc" "$factory_addr" "bridge()(address)") || return 1
  implementation=$(evm_read "$rpc" "$factory_addr" "implementation()(address)") || return 1
  info "Pocket implementation: $implementation"
  print_verification "Bridge" "${bridge_addr,,}" "${on_bridge,,}"
  [[ "${bridge_addr,,}" == "${on_bridge,,}" ]] || return 1
  _evm_factory_verify_config "$rpc" "$factory_addr" "$receiver" "$min_amount" || return 1

  if prompt_confirm "Verify factory source on block explorer?"; then
    local api_var="${CHAIN_EXPLORER_API_VAR[$chain]:-}" api_key="" constructor_args
    [[ -n "$api_var" ]] && api_key="${!api_var:-}"
    if [[ -z "$api_key" ]]; then
      warn "No explorer API key configured. Skipping source verification."
    else
      constructor_args=$(cast abi-encode 'constructor(address,bytes32,uint64)' "$bridge_addr" "$receiver" "$min_amount") || return 1
      info "Verifying factory source on $chain_name..."
      if forge verify-contract \
        --root "$PROJECT_ROOT/contracts/evm" --rpc-url "$rpc" \
        --chain "$chain_id" --verifier etherscan --watch \
        --etherscan-api-key "$api_key" --constructor-args "$constructor_args" \
        "$factory_addr" "src/Pocket1024Factory.sol:Pocket1024Factory" \
        >/dev/null 2>&1; then
        success "Factory source verified."
      else
        warn "Source verification failed (can be retried later)."
      fi
    fi
  fi
  return 0
}
