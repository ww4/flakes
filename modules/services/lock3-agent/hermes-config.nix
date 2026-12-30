# Hermes settings the agent can't change (Hermes "managed scope"). Key names
# are v1.1.2's; check them against hermes_cli/config_defaults.py on a bump.
#
# Data rule until Chris decides otherwise: nothing goes to a model or service
# other than Anthropic unless he picks it himself. So there is no automatic
# fallback, and every side task is pinned (left alone, Hermes picks its own).
#
# For Claude, API keys only: Anthropic wants automated use billed per token.
# Never a Claude subscription login or claude-oauth-token here.
{ lib }:

let
  routine = { provider = "anthropic"; model = "claude-haiku-5-5"; };
  main = { provider = "anthropic"; model = "claude-sonnet-5-6"; };
  hard = { provider = "anthropic"; model = "claude-opus-5-6"; };
  backup = { provider = "openrouter"; model = "z-ai/glm-5.3"; };

  sideTasks = [
    "vision" "compression" "approval" "review" "mcp" "title_generation"
    "memory_query_rewrite" "tts_audio_tags" "voice_chat" "triage_specifier"
    "kanban_decomposer" "profile_describer" "goal_judge" "group_router"
    "curator" "monitor" "background_review" "moa_reference" "moa_aggregator"
  ];
in
{
  model = { inherit (main) provider; default = main.model; base_url = ""; };
  # Approved models, for `lock3-agent model NAME` and `lock3-agent drill NAME`.
  model_aliases = { inherit main routine hard backup; };
  fallback_providers = [ ];

  # Helpers: the agent picks one of these names per job. Not GLM (`backup`)
  # until Chris says client details may go there.
  delegation = {
    backend = "model_map";
    backends.model_map = {
      default = "routine";
      options = [
        (routine // { name = "routine"; description = "Cheap. Lookups, summaries, sorting, tidying notes, first drafts."; })
        (main // { name = "main"; description = "Careful everyday work, when routine got it wrong twice."; })
        (hard // { name = "hard"; description = "Expensive. Hard faults, security questions, anything hard to undo."; })
      ];
    };
    fallback_providers = [ ];
    max_concurrent_children = 3;
    max_spawn_depth = 1; # helpers don't start helpers
    subagent_auto_approve = false;
  };

  auxiliary = lib.genAttrs sideTasks (_: routine) // {
    # Closes the automatic OpenRouter lane: free-only, and this isn't free.
    free_only = true;
    openrouter_model = "anthropic/claude-haiku-5.5";
  };

  # Only OpenRouter hosts that don't keep prompts.
  provider_routing.data_collection = "deny";

  approvals = {
    mode = "manual";
    cron_mode = "deny";
    single_query_mode = "deny";
    unattended_mode = "deny";
    tools.send_message = "deny"; # no route to a client from here
  };

  security = {
    allow_private_urls = false;
    protected_instruction_files = true;
    # Off, or every start installs the default plugins, chat connectors included.
    allow_lazy_installs = false;
  };

  # Hermes's built-in search rotates through four free outside services, which
  # would see whatever it searches for. Off until Chris picks one.
  web = { keyless_fallback = false; keyless_rescue = false; };

  plugins = {
    enabled = [
      "lock3-record" # labels every answer, stops the wrong main model
      "advanced-delegation" # a model per helper job
    ];
    disabled = [ ]; # pinned too: this list beats `enabled`, and the agent can write it
    auto_update_check_hours = 0;
    auto_apply = false;
  };
  updates.check = false; # versions change here, by pull request
  telemetry.shared_metrics = { enabled = false; send = false; };
  display.prompt_suggestions = false; # one paid request each
  goals.max_turns = 25;
}
