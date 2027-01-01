#--
# Copyright 2010 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of OSPFv2.
# SPDX-License-Identifier: BSD-2-Clause
#++

require_relative './lsa'
require_relative './router'
require_relative './network'
require_relative './summary'
require_relative './external'
require_relative './traffic_engineering'
require_relative './opaque_lsa'

module OSPFv2
  class Lsa
    class << self
      def factory(arg)
        if arg.is_a?(String)
          return unless (arg.size>=20)
          case arg.slice(3,1).unpack('C')[0]
          when 1 ; OSPFv2::Router.new_ntop(arg)
          when 2 ; OSPFv2::Network.new_ntop(arg)
          when 3 ; OSPFv2::Summary.new_ntop(arg)
          when 4 ; OSPFv2::AsbrSummary.new_ntop(arg)
          when 5 ; OSPFv2::AsExternal.new_ntop(arg)
          when 7 ; OSPFv2::AsExternal7.new_ntop(arg)
          when 9,10,11
            # Opaque types are a registry: TE has its own class, any other
            # is an OpaqueLsa, kept as it came (RFC 5250, unknown types too).
            _, opaque_type = arg.unpack('NC')
            opaque_type == 1 ? OSPFv2::TrafficEngineering.new_ntop(arg) : OSPFv2::OpaqueLsa.new_ntop(arg)
          else 
            raise ArgumentError, "unsupported LSA: #{arg.inspect[0,80]}"
          end
        elsif arg.is_a?(Hash)
          case arg[:ls_type]
          when :router        ; OSPFv2::Router.new_hash(arg)
          when :network       ; OSPFv2::Network.new_hash(arg)
          when :summary       ; OSPFv2::Summary.new_hash(arg)
          when :asbr_summary  ; OSPFv2::AsbrSummary.new_hash(arg)
          when :as_external   ; OSPFv2::AsExternal.new_hash(arg)
          when :as_external7  ; OSPFv2::AsExternal7.new_hash(arg)
          when :area, :link_local, :domain
            case arg[:opaque_type]
            when 1, :te_lsa
              OSPFv2::TrafficEngineering.new_hash(arg)
            else
              OSPFv2::OpaqueLsa.new_hash(arg)
            end
          else
            raise ArgumentError, "unsupported LSA: #{arg.inspect[0,80]}"
          end
        elsif arg.is_a?(Lsa)
          factory(arg.encode)
        end
      end
    end
  end
end
