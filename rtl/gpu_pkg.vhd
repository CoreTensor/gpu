-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gpu_pkg.vhd
-- Standard: VHDL-2008
-- GPU derived constants not yet auto-generated.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_hw_pkg.all;

package gpu_pkg is

    ---------------------------------------------------------------------------
    -- Device Capabilities (compound bitfield — defer generation)
    ---------------------------------------------------------------------------
    constant GPU_DEVICE_CAPS_VAL : std_logic_vector(31 downto 0) :=
        x"0000" &                    -- reserved
        "0000" &                     -- reserved
        "0010" &                     -- 2 SMs
        "0" & "111" &               -- COPY + ASYNC_C + GFXC engines
        x"0";                        -- reserved

end package gpu_pkg;
