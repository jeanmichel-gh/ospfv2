#--
# Copyright 2010 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of OSPFv2.
# SPDX-License-Identifier: BSD-2-Clause
#++

require_relative './neighbor_state'
module OSPFv2
  module NeighborState

    # RFC 2328 10.1 ExStart: decide master/slave and the initial DD
    # sequence number. Entering the state resets the adjacency and sends
    # an empty DD with I, M and MS set, retransmitted until answered.
    class ExStart < State
      def initialize(n)
        @neighbor = n
        n.instance_eval do
          reset_lsdb_view
          @ls_req_list = {}
          cancel_adjacency_timers
          @last_dd_seqn = dd_sequence_number
          dd = DatabaseDescription.new router_id: @router_id, area_id: @area_id,
                                       imms: 7, dd_sequence_number: @last_dd_seqn
          send_dd dd, true
        end
      end

      def negotiation_done
        @neighbor.instance_eval do
          dd_rxmt_interval.cancel
          new_state Exchange.new, 'negotiation_done'
        end
      end
    end
  end
end
