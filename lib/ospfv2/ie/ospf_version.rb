#--
# Copyright 2010 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of OSPFv2.
# SPDX-License-Identifier: BSD-2-Clause
#++

module OSPFv2
class OspfVersion
  def initialize(version=2)
    case version
    when :v2, 2 ; @ospf_version = 2
    when :v3, 3 ; @ospf_version = 3
    else
      @ospf_version = 0
    end
  end
  def to_hash
    to_i
  end
  def to_i
    @ospf_version
  end
  def to_s
    self.class.to_s.split('::').last + ": #{to_sym}"
  end
  def to_sym
    case @ospf_version
    when 2  ; :v2
    when 3  ; :v3
    else
      ':v?'
    end
  end

  def encode
    [@ospf_version].pack('C')
  end
  alias :enc  :encode
  
end
end

