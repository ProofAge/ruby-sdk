# frozen_string_literal: true

require_relative "support"

# Run in the master by a before_fork hook: the connection warmed at boot must still be the same
# object and answer correctly after earlier children came and went. Appends one JSON line.
module ParentProbe
  module_function

  def record!(path)
    @before ||= ForkSupport.idle_connections.map(&:object_id) # the first fork is at boot, after the warm-up
    state = ForkSupport.parent_state(@before)
    File.open(path, "a") { |f| f.puts(JSON.generate(state)) }
  end
end
