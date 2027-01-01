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
    class Loading < State
      def initialize(neighbor)
        neighbor.start_periodic_rxmt
        neighbor.start_ls_refresh
      end
    end
  end
end
