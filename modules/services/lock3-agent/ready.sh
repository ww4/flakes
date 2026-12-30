# lock3-agent-ready KEYFILE PLAYBOOK
# Exit 0 only when both model keys are real and the rules are in place.
# Never prints a value.
keys=$1
playbook=$2

for name in OPENROUTER_API_KEY ANTHROPIC_API_KEY; do
  if ! grep -qE "^${name}=[^[:space:]]{20,}$" "$keys" ||
    grep -qiE "^${name}=.*(REPLACE|PLACEHOLDER)" "$keys"; then
    echo "lock3-agent stays off: $name is not set yet"
    exit 1
  fi
done

for file in AGENTS.md SOUL.md; do
  if [ ! -s "$playbook/$file" ]; then
    echo "lock3-agent stays off: the playbook has no $file yet"
    exit 1
  fi
done
