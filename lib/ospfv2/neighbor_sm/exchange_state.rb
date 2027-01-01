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
    class Exchange < State
      def seq_number_mismatch(neighbor)
        change_state(neighbor, ExStart.new(neighbor), 'seq_number_mismatch')
      end
    end
  end
end