# lock3-agent-admin COMMAND: the root half of `lock3-agent`. No model runs any
# of this, so it works however lost the agent is.
#
#   regen        write Hermes's settings from the defaults plus Chris's choice
#   model [NAME] show the main model, or test an approved one and switch to it
#   reset        back to the default main model and list, and restart the agent
#   drill [NAME] run the routine jobs on one model (default: routine)
#
# DEFAULTS, MANAGED_DIR, AGENT_UID and UNIT come from the module.
dir=$MANAGED_DIR
choice=$dir/../main-model.json

entry() { # NAME -> {"provider","model"} from the approved models
  jq -ce --arg n "$1" '.model_aliases[$n] // empty | {provider, model}' "$DEFAULTS" ||
    { echo "$1 is not an approved model. Choose from: $(jq -r '.model_aliases | keys | join(", ")' "$DEFAULTS")" >&2; return 1; }
}

publish() { # FILE: from stdin, whole or not at all
  local tmp
  tmp=$(mktemp "$dir/.new.XXXXXX")
  cat >"$tmp"
  jq -e . "$tmp" >/dev/null || { rm -f "$tmp"; return 1; }
  chmod 0444 "$tmp"
  mv -f "$tmp" "$dir/$1"
}

regen() { # [MODEL ON TRIAL]
  mkdir -p "$dir"
  chmod 0755 "$dir"
  local pick
  # A damaged choice falls back to the default model instead of failing.
  if ! pick=$(jq -ce 'select((.provider | type) == "string" and (.model | type) == "string") | {provider, model}' "$choice" 2>/dev/null); then
    [ ! -e "$choice" ] || echo "main-model.json is damaged; using the default main model" >&2
    pick=$(jq -c '{provider: .model.provider, model: .model.default}' "$DEFAULTS")
  fi
  jq --argjson p "$pick" '.model.provider = $p.provider | .model.default = $p.model' "$DEFAULTS" | publish config.yaml
  jq -n --argjson p "$pick" --arg t "${1:-}" --slurpfile d "$DEFAULTS" \
    '{approved: ([$d[0].model.default, $p.model] | unique), trial: (if $t == "" then [] else [$t] end)}' | publish main-models.json
}

trial() { # main|drill NAME
  local pick model provider
  pick=$(entry "$2")
  model=$(jq -r .model <<<"$pick")
  provider=$(jq -r .provider <<<"$pick")
  regen "$model"
  trap 'regen' EXIT
  docker exec --user "$AGENT_UID:$AGENT_UID" -e HOME=/opt/data -w /playbook lock3-agent \
    python3 /playbook/tools/trial.py "$1" "$model" "$provider"
}

case "${1:-}" in
  regen) regen ;;
  reset)
    rm -f "$choice"
    regen
    systemctl restart "$UNIT"
    echo "Reset. Main model: $(jq -r .model.default "$dir/config.yaml"). Start a new chat; an old one needs /model reset."
    ;;
  model)
    if [ -z "${2:-}" ]; then
      jq -r '"Main model: \(.model.default) from \(.model.provider)"' "$dir/config.yaml"
      exit 0
    fi
    pick=$(entry "$2")
    trial main "$2" || { echo "Not switched." >&2; exit 1; }
    printf '%s\n' "$pick" >"$choice"
    regen
    echo "The main model is now $(jq -r .model <<<"$pick"). It takes effect in new chats."
    ;;
  drill) trial drill "${2:-routine}" ;;
  *) echo "usage: lock3-agent model [NAME] | reset | drill [NAME]" >&2; exit 64 ;;
esac
