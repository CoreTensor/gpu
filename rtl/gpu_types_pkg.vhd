-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gpu_types_pkg.vhd
-- Standard: VHDL-2008
-- GPU record types: impl-specific (PTE, TLB, walker, compute pipeline)
-- Generated types are in gpu_types_gen_pkg.vhd

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_pkg.all;

package gpu_types_pkg is

    ---------------------------------------------------------------------------
    -- Page Table Entry (design.md section 6.3, 64 bits)
    ---------------------------------------------------------------------------
    type pte64_t is record
        present  : std_logic;
        write    : std_logic;
        user     : std_logic;
        uncached : std_logic;
        exec     : std_logic;
        global   : std_logic;
        ppn      : std_logic_vector(39 downto 0);  -- PA[51:12]
    end record pte64_t;

    constant PTE64_INIT : pte64_t := (
        present  => '0',
        write    => '0',
        user     => '0',
        uncached => '0',
        exec     => '0',
        global   => '0',
        ppn      => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- VM: TLB Request/Response (design.md section 6)
    ---------------------------------------------------------------------------
    constant ACCESS_READ  : std_logic_vector(1 downto 0) := "00";
    constant ACCESS_WRITE : std_logic_vector(1 downto 0) := "01";
    constant ACCESS_EXEC  : std_logic_vector(1 downto 0) := "10";

    type tlb_req_t is record
        valid       : std_logic;
        vmid        : std_logic_vector(3 downto 0);
        va          : std_logic_vector(63 downto 0);
        access_type : std_logic_vector(1 downto 0);
        tag         : std_logic_vector(7 downto 0);
    end record tlb_req_t;

    constant TLB_REQ_INIT : tlb_req_t := (
        valid       => '0',
        vmid        => (others => '0'),
        va          => (others => '0'),
        access_type => (others => '0'),
        tag         => (others => '0')
    );

    type tlb_resp_t is record
        valid : std_logic;
        hit   : std_logic;
        pa    : std_logic_vector(63 downto 0);
        fault : std_logic;
        tag   : std_logic_vector(7 downto 0);
    end record tlb_resp_t;

    constant TLB_RESP_INIT : tlb_resp_t := (
        valid => '0',
        hit   => '0',
        pa    => (others => '0'),
        fault => '0',
        tag   => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- VM: Page Walker Request/Response
    ---------------------------------------------------------------------------
    type walker_req_t is record
        valid       : std_logic;
        vmid        : std_logic_vector(3 downto 0);
        va          : std_logic_vector(63 downto 0);
        pt_root     : std_logic_vector(63 downto 0);
        access_type : std_logic_vector(1 downto 0);
    end record walker_req_t;

    constant WALKER_REQ_INIT : walker_req_t := (
        valid       => '0',
        vmid        => (others => '0'),
        va          => (others => '0'),
        pt_root     => (others => '0'),
        access_type => (others => '0')
    );

    type walker_resp_t is record
        valid        : std_logic;
        hit          : std_logic;
        pa           : std_logic_vector(63 downto 0);
        fault        : std_logic;
        fault_reason : std_logic_vector(31 downto 0);
        vmid         : std_logic_vector(3 downto 0);
        va           : std_logic_vector(63 downto 0);
    end record walker_resp_t;

    constant WALKER_RESP_INIT : walker_resp_t := (
        valid        => '0',
        hit          => '0',
        pa           => (others => '0'),
        fault        => '0',
        fault_reason => (others => '0'),
        vmid         => (others => '0'),
        va           => (others => '0')
    );

    ---------------------------------------------------------------------------
    -- VM: TLB Invalidation
    ---------------------------------------------------------------------------
    constant INV_BY_VMID  : std_logic_vector(1 downto 0) := "00";
    constant INV_BY_VA    : std_logic_vector(1 downto 0) := "01";
    constant INV_GLOBAL   : std_logic_vector(1 downto 0) := "10";

    ---------------------------------------------------------------------------
    -- Compute: Dispatch + Workgroup + Wave State
    ---------------------------------------------------------------------------
    type dispatch_info_t is record
        kernel_addr : std_logic_vector(63 downto 0);
        param_addr  : std_logic_vector(63 downto 0);
        desc_root   : std_logic_vector(31 downto 0);
        grid_x      : std_logic_vector(15 downto 0);
        grid_y      : std_logic_vector(15 downto 0);
        grid_z      : std_logic_vector(15 downto 0);
        group_x     : std_logic_vector(15 downto 0);
        group_y     : std_logic_vector(15 downto 0);
        group_z     : std_logic_vector(15 downto 0);
    end record dispatch_info_t;

    constant DISPATCH_INFO_INIT : dispatch_info_t := (
        kernel_addr => (others => '0'),
        param_addr  => (others => '0'),
        desc_root   => (others => '0'),
        grid_x      => (others => '0'),
        grid_y      => (others => '0'),
        grid_z      => (others => '0'),
        group_x     => (others => '0'),
        group_y     => (others => '0'),
        group_z     => (others => '0')
    );

    -- Shader type constants
    constant SHADER_TYPE_CS : std_logic_vector(1 downto 0) := "00"; -- Compute
    constant SHADER_TYPE_VS : std_logic_vector(1 downto 0) := "01"; -- Vertex
    constant SHADER_TYPE_FS : std_logic_vector(1 downto 0) := "10"; -- Fragment

    type workgroup_desc_t is record
        wg_id_x      : std_logic_vector(15 downto 0);
        wg_id_y      : std_logic_vector(15 downto 0);
        wg_id_z      : std_logic_vector(15 downto 0);
        kernel_addr  : std_logic_vector(63 downto 0);
        param_addr   : std_logic_vector(63 downto 0);
        desc_root    : std_logic_vector(31 downto 0);
        group_x      : std_logic_vector(15 downto 0);
        group_y      : std_logic_vector(15 downto 0);
        group_z      : std_logic_vector(15 downto 0);
        max_regs     : std_logic_vector(5 downto 0);
        shared_bytes : std_logic_vector(15 downto 0);
        entry_pc     : std_logic_vector(31 downto 0);
        num_waves    : std_logic_vector(3 downto 0);
        shader_type  : std_logic_vector(1 downto 0); -- CS/VS/FS
    end record workgroup_desc_t;

    constant WORKGROUP_DESC_INIT : workgroup_desc_t := (
        wg_id_x      => (others => '0'),
        wg_id_y      => (others => '0'),
        wg_id_z      => (others => '0'),
        kernel_addr  => (others => '0'),
        param_addr   => (others => '0'),
        desc_root    => (others => '0'),
        group_x      => (others => '0'),
        group_y      => (others => '0'),
        group_z      => (others => '0'),
        max_regs     => (others => '0'),
        shared_bytes => (others => '0'),
        entry_pc     => (others => '0'),
        num_waves    => (others => '0'),
        shader_type  => "00"
    );

    type wave_state_t is record
        valid        : std_logic;
        pc           : std_logic_vector(31 downto 0);
        exec_mask    : std_logic_vector(15 downto 0);
        wg_id        : std_logic_vector(7 downto 0);
        wave_id      : std_logic_vector(3 downto 0);
        barrier_wait : std_logic;
        scoreboard   : std_logic_vector(63 downto 0);
    end record wave_state_t;

    constant WAVE_STATE_INIT : wave_state_t := (
        valid        => '0',
        pc           => (others => '0'),
        exec_mask    => (others => '0'),
        wg_id        => (others => '0'),
        wave_id      => (others => '0'),
        barrier_wait => '0',
        scoreboard   => (others => '0')
    );

end package gpu_types_pkg;
