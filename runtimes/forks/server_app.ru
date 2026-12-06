# frozen_string_literal: true

# The Rack app served by Puma and Unicorn: GET /?marker=X creates a verification through the
# shared client and answers "<pid> <echoed external_id>". The pool is warmed at load, before the fork.
require_relative "support"

ForkSupport.warm!

run lambda { |env|
  marker = env["QUERY_STRING"][/marker=([\w.-]+)/, 1]
  _sent, got = ForkSupport.echo(marker)
  [200, {"content-type" => "text/plain"}, ["#{Process.pid} #{got}"]]
}
