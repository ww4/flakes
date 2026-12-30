# Hermes settings the agent can't change (Hermes "managed scope"). Key names
# are v1.1.2's; check them against hermes_cli/config_defaults.py on a bump.
#
# Data rule until Chris decides otherwise: nothing goes to a model or service
# other than Anthropic unless he picks it himself. So there is no automatic
# fallback, and every side task is pinned (left alone, Hermes picks its own).
{ lib }:

let
  routine = { provider = "anthropic"; model = "claude-haiku-5-5"; };
  chef = { provider = "anthropic"; model = "claude-sonnet-5-6"; };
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
  model = { inherit (chef) provider; default = chef.model; base_url = ""; };
  model_aliases = { inherit routine chef hard backup; }; # /model hard
  fallback_providers = [ ];

  delegation = routine // {
    fallback_providers = [ ];
    max_concurrent_children = 3;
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

  plugins = { auto_update_check_hours = 0; auto_apply = false; };
  updates.check = false; # versions change here, by pull request
  telemetry.shared_metrics = { enabled = false; send = false; };
  display.prompt_suggestions = false; # one paid request each
  goals.max_turns = 25;
}
