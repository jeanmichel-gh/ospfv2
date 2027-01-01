#--
# Copyright 2010 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of OSPFv2.
# SPDX-License-Identifier: BSD-2-Clause
#++

require_relative '../infra/ospf_common'
require_relative '../infra/ospf_constants'

module OSPFv2

class InterfaceMtu
  include Common
  
  extend OSPFv2::Attributes
  
  attr_checked :interface_mtu do |x|
    (0..0xffff).include?(x)
  end
  
  def initialize(interface_mtu=1500)
    self.interface_mtu=interface_mtu
  end
  
  def to_i
    interface_mtu
  end
  
  def number_of_lsa
    @noh ||= ((to_i - OSPFv2::PACKET_HEADER_LEN) / OSPFv2::LSA_HEADER_LEN) - 1
  end
  
  def to_s
    self.class.to_s.split('::').last + ": #{to_i}"
  end
  
  def encode(fmt='n')
    [interface_mtu].pack(fmt)
  end
  alias :enc  :encode
  
  def to_hash
    to_i
  end
  
end
end

