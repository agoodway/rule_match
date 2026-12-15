defmodule RuleMatch.Decision do
  @moduledoc "Ranked evidence and composed author data from one successful evaluation."
  defstruct status: :no_match,
            matches: [],
            selected_ids: [],
            selected: [],
            outcome: nil,
            skipped_ids: [],
            explanations: nil,
            fingerprint: nil,
            winner_id: nil
end
