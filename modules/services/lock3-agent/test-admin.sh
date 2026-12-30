# Runs at build time: a failure here stops the deploy. Docker and systemctl are
# stand-ins; $ADMIN and $DEFAULTS are the real ones.
export MANAGED_DIR=$PWD/state/managed AGENT_UID=1010 UNIT=test.service
mkdir -p stubs
printf '#!%s\necho "$@" >>calls; exit "$(cat verdict)"\n' "$BASH" >stubs/docker
printf '#!%s\necho "systemctl $*" >>calls\n' "$BASH" >stubs/systemctl
chmod +x stubs/*
export PATH=$PWD/stubs:$PATH

run() { bash -euo pipefail "$ADMIN" "$@"; }
model() { jq -r .model.default state/managed/config.yaml; }
lists() { jq -c '[.approved, .trial]' state/managed/main-models.json; }
is() { [ "$1" = "$2" ] || { echo "FAIL $3: got $1, want $2"; exit 1; }; }

good=$(jq -r .model.default "$DEFAULTS")
weak=$(jq -r .model_aliases.routine.model "$DEFAULTS")
strong=$(jq -r .model_aliases.hard.model "$DEFAULTS")

run regen
is "$(model)" "$good" "default main model"

echo 1 >verdict
if run model routine; then echo "FAIL: switched after a failed test"; exit 1; fi
is "$(model)" "$good" "a model that fails the test is not used"
is "$(lists)" "[[\"$good\"],[]]" "the trial permission is taken back"

echo 0 >verdict
run model hard
is "$(model)" "$strong" "a model that passes is used"

# Chris's first attempt: a weak model in charge, unable to switch itself back.
echo "{\"provider\":\"anthropic\",\"model\":\"$weak\"}" >state/main-model.json
run regen
is "$(model)" "$weak" "weak model in charge"
rm calls
run reset
is "$(model)" "$good" "reset recovers"
is "$(lists)" "[[\"$good\"],[]]" "reset leaves only the default allowed"
is "$(cat calls)" "systemctl restart test.service" "reset restarts the agent and runs no model"

echo '{{{' >state/main-model.json
run regen
is "$(model)" "$good" "a damaged choice falls back"

if run model nonsense || run drill nonsense; then echo "FAIL: unknown name accepted"; exit 1; fi
echo "all passed"
