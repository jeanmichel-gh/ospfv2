#--
# Copyright 2010 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of OSPFv2.
# SPDX-License-Identifier: BSD-2-Clause
#++

module OSPFv2
  module LSDB
    ROUTER_ID_BASE=0x01000000
    EXTERNAL_BASE_ADDRESS='50.0.0.0/24'
    SUMMARY_BASE_ADDRESS='30.0.0.0/24'
    NETWORK_BASE_ADDRESS='20.0.0.0/24'
    LINK_BASE_ADDRESS='13.0.0.0/30'
  end
end
