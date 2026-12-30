# lock3-agent-ready KEYFILE PLAYBOOK
# Exit 0 only when both model keys are real API keys and the rules and the
# model guard are in place. Never prints a value.
keys=$1
playbook=$2

off() {
  echo "lock3-agent stays off: $1"
  exit 1
}

# API keys only. Anthropic wants automated use billed per token, which an API key
# is. A Claude subscription token (sk-ant-oat...) here would risk the account.
if grep -qE 'sk-ant-oat|^(ANTHROPIC_TOKEN|ANTHROPIC_AUTH_TOKEN|CLAUDE_CODE_OAUTH_TOKEN)=' "$keys"; then
  off "the key file holds a Claude subscription login; use an API key"
fi
grep -qE '^OPENROUTER_API_KEY=sk-or-[^[:space:]]{20,}$' "$keys" || off "OPENROUTER_API_KEY is not set yet"
grep -qE '^ANTHROPIC_API_KEY=sk-ant-api[^[:space:]]{20,}$' "$keys" || off "ANTHROPIC_API_KEY is not set yet"

for file in AGENTS.md SOUL.md tools/trial.py hermes-plugin/lock3-record/__init__.py; do
  [ -s "$playbook/$file" ] || off "the playbook has no $file yet"
done
