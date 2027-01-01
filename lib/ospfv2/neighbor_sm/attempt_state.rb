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

    class Attempt < State

      def recv_hello(neighbor, hello, *args)
        super
        #TODO: check hello dead and hello interval and netmask ?
        two_way_received(neighbor) if hello.has_neighbor?(neighbor.router_id)
      end
      
      def two_way_received(neighbor)
        new_state neighbor, ExStart.new(neighbor), 'two_way_received'
      end
      
    end
    
  end
  
end