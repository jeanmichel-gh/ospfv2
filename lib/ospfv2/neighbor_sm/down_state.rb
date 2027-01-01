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

    class Down < State
      
      def start(neighbor)
        neighbor.instance_eval {
          new_state Attempt.new, 'start'
        }
      end

      def recv_hello(neighbor, rcv_hello, *args)
        super
        new_state neighbor, Init.new, 'recv_hello'
      end

    end

  end

end

