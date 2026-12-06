# frozen_string_literal: true

module OSPFv2
  module Fault
    # Behaviours (docs/design/ti-lfa.md, "The simulator"; step 4c):
    # misbehaviour over time, a script the simulator runs
    # (Simulator#behave, POST /api/behave). As isis4r-sim's
    # (ISIS::Fault::BEHAVIOURS), with OSPF's sections.
    #
    # Each entry: [name, what the simulator does, rfc, what the RFC
    # expects of the routers that learn it, its parameters with their
    # defaults, the parameters that must be given]. flap's down and up
    # default to nil: the simulator's RouterDeadInterval and
    # HelloInterval then give them.
    BEHAVIOURS = [
      [:flap, "stops the simulator's hellos for down seconds, then sends them for up seconds, count times; " \
              'down is the RouterDeadInterval and one HelloInterval unless given, up the RouterDeadInterval',
       'RFC 2328 10.2, 10.3',
       'the router across the segment declares the simulator down when its RouterDeadInterval runs out ' \
       '(InactivityTimer), uses its repairs until SPF converges, and has the adjacency and its backups ' \
       'again once hellos return; after the last, they are those it had before',
       { count: 3, down: nil, up: nil }, []],
      [:stale_lsa, "the routers at the far end of router's links report them down, while router's own LSAs " \
                   'stay as they were, never refreshed, until /api/behave/stop',
       'RFC 2328 16.1 (2)(b), 14',
       "no route and no repair crosses router, since its links have no link back; router's LSAs age out " \
       'at MaxAge, an hour after they were last sent',
       { router: nil }, [:router]],
      [:srgb_change, "router's Router Information LSA carries its SRGB moved to start, 100000 labels up unless " \
                     'given, while its Node-SID keeps its index',
       'RFC 8665 3.2, RFC 9855 7.1',
       "a label in router's SRGB moves with the block: a repair's last label when router is Q, " \
       'and a route\'s label when router is the next hop',
       { router: nil, start: nil }, [:router]]
    ].freeze

    # How far srgb_change moves a block unless told.
    SRGB_MOVE = 100_000

    module_function

    def behaviour_names = BEHAVIOURS.map(&:first)

    # The behaviours, as Hashes.
    def behaviours
      BEHAVIOURS.map do |name, description, rfc, expect, params, required|
        { name: name, description: description, rfc: rfc, expect: expect, params: params, required: required }
      end
    end

    def behaviour(name)
      behaviours.find { |e| e[:name] == name.to_s.to_sym } or
        raise ArgumentError, "unknown behaviour #{name.inspect}; the behaviours are #{behaviour_names.join(', ')}"
    end
  end
end
