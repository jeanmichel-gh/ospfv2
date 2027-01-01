#--
# Copyright 2010 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of OSPFv2.
# SPDX-License-Identifier: BSD-2-Clause
#++

require_relative '../infra/ospf_common'

module OSPFv2

class Metric
  include Common
  
  attr_reader  :metric
  extend OSPFv2::Attributes
  attr_checked :metric do |x|
    (0..0xffffff).include?(x)
  end
  
  def initialize(metric=0)
    self.metric=metric
  end
  
  def to_i
    metric
  end
  
  def to_s
    self.class.to_s.split('::').last + ": #{to_i}"
  end
  
  def to_s_junos
    "Topology default (ID 0) -> Metric: #{to_i}"
  end
  
  def encode(fmt='N')
    [metric].pack(fmt)
  end
  alias :enc  :encode
  
  def to_hash
    to_i
  end
  
end

module CommonMetric
  def mt_metrics=(val)
    [val].flatten.each { |x| self << x }
  end
  
  def <<(metric)
    @mt_metrics ||=[]
    @mt_metrics << MtMetric.new(metric)
    self
  end
end

end

