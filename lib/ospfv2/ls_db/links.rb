#--
# Copyright 2010 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of OSPFv2.
# SPDX-License-Identifier: BSD-2-Clause
#++

require_relative '../infra/ospf_common'
require_relative '../ie/id'
require_relative '../ie/metric'
require_relative '../ie/mt_metric'
require_relative './common'

module OSPFv2::LSDB

  class Link

    class << self
        
      def <<(val)
        @_links ||={}
        @_links.store(val.id, val)
      end

      def all
        @_links ||={}
        @_links
      end

      def ids
        @_links ||={}
        @_links.keys
      end

      def count
        @count ||= 0
      end

      def incr_count
        self.count
        @count += 1
      end

      def reset
        @_links={}
        @count = nil
        @base_addr = nil
      end

      def base_ip_addr(addr=LINK_BASE_ADDRESS)
        @base_addr ||= IPAddr.new(addr)
      end

      def find_by_id(router_id)
        all.find_all { |k,v| v.router_id.to_ip == router_id }
      end

      def reset_ip_addr
        @base_addr=nil
      end
      
      def [](val)
        @_links[val]
      end

    end
    
    include OSPFv2::Common

    #FIXME: all IE should be in an IE namespace
    RouterId = Class.new(OSPFv2::Id)
    NeighborId = Class.new(OSPFv2::Id)

    attr_reader :router_id, :neighbor_id, :metric
    attr_writer :metric

    #TODO: :metric => [10,20] ... revisit
    #      :metric_ifa => 10, :metric_ifb=>20
    def initialize(arg={})
      @_state = :down
      @_id = self.class.incr_count
      @prefix=nil
      @router_id= RouterId.new arg[:router_id] || '1.1.1.1'
      @neighbor_id= NeighborId.new arg[:neighbor_id] || '2.2.2.2'
      @metric = 1
      set arg
      @lsas=[]
      Link << self
      self
    end
    [:local, :remote].each_with_index { |n,i| 
      define_method("#{n}_prefix") do
        instance_variable_set("@_#{n}_prefix", _address_(i+1))
      end 
    }

    def id
      @_id
    end

    attr_reader :local_lsa, :remote_lsa

    def local_lsa=(lsa)
      @local_lsa=lsa
    end
    
    def remote_lsa=(lsa)
      @remote_lsa=lsa
    end    

    def network
      @network ||=IPAddr.new(OSPFv2::IP.nth_network(Link.base_ip_addr, @_id-1))
    end

    def to_s
      rid = router_id.to_s.split(":")
      nid = neighbor_id.to_s.split(":")
      sprintf("%3d\# %s: %-15.15s  %s:%-15.15s Network %-15.15s %s",
      @_id, rid[0], rid[1], nid[0], nid[1], network_to_s, metric)
    end

    def network_to_s
      OSPFv2::IP.to_s_net(network)
    end

    def method_missing(name, *args, &block)
      if name.to_s =~ /^(local|remote)_address/
        (__send__ "#{$1}_prefix").split('/')[0]
      else
        super
      end
    end

    private

    def _address_(host=1)
      OSPFv2::IP.host(network, host)
    end

  end
  
end

