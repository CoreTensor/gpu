-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_frag_dispatch.vhd
-- Standard: VHDL-2008
-- Fragment dispatch: packs quads into SM waves.
-- Accepts frag_quad_t from rasterizer (after Hi-Z).
-- Packs 4 quads into one 16-lane SM wave (4 quads x 4 pixels = 16 lanes).
-- Sets fragment SREGs (FRAG_X, FRAG_Y, BARY_I, BARY_J, FRAG_Z).
-- Outputs workgroup_desc_t with shader_type=FS.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_types_pkg.all;
use work.gpu_gfx_pkg.all;
use work.safe_numeric_pkg.all;

entity gfx_frag_dispatch is
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;

        -- Input fragment quads (from Hi-Z or rasterizer)
        in_quad     : in  frag_quad_t;
        in_valid    : in  std_logic;
        in_ready    : out std_logic;

        -- Fragment shader address and descriptor info
        fs_addr     : in  std_logic_vector(63 downto 0);
        desc_root   : in  std_logic_vector(31 downto 0);
        param_addr  : in  std_logic_vector(63 downto 0);

        -- Output workgroup descriptor (to SM cluster)
        wg_valid    : out std_logic;
        wg_desc     : out workgroup_desc_t;
        wg_ready    : in  std_logic;

        -- Done pulse: wave was accepted
        done        : out std_logic
    );
end entity gfx_frag_dispatch;

architecture rtl of gfx_frag_dispatch is

    constant QUADS_PER_WAVE : positive := 4;

    type state_t is (FD_IDLE, FD_COLLECT, FD_EMIT, FD_WAIT_ACK);
    signal state : state_t := FD_IDLE;

    -- Quad accumulator: store up to 4 quads
    type quad_store_t is array (0 to QUADS_PER_WAVE - 1) of frag_quad_t;
    signal quads     : quad_store_t := (others => FRAG_QUAD_INIT);
    signal quad_cnt  : unsigned(2 downto 0) := (others => '0');

begin

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state    <= FD_IDLE;
                quad_cnt <= (others => '0');
                quads    <= (others => FRAG_QUAD_INIT);
                wg_valid <= '0';
                wg_desc  <= WORKGROUP_DESC_INIT;
                in_ready <= '1';
                done     <= '0';
            else
                done <= '0';

                case state is
                    when FD_IDLE =>
                        in_ready <= '1';
                        wg_valid <= '0';
                        quad_cnt <= (others => '0');
                        if in_valid = '1' then
                            quads(0) <= in_quad;
                            quad_cnt <= to_unsigned(1, 3);
                            state    <= FD_COLLECT;
                        end if;

                    when FD_COLLECT =>
                        in_ready <= '1';
                        wg_valid <= '0';
                        if in_valid = '1' then
                            quads(safe_to_nat(quad_cnt)) <= in_quad;
                            if quad_cnt = QUADS_PER_WAVE - 1 then
                                -- All 4 quads collected, emit wave
                                in_ready <= '0';
                                state    <= FD_EMIT;
                                quad_cnt <= quad_cnt + 1;
                            else
                                quad_cnt <= quad_cnt + 1;
                            end if;
                        end if;

                    when FD_EMIT =>
                        in_ready <= '0';
                        -- Build workgroup descriptor directly into output
                        wg_desc.kernel_addr  <= fs_addr;
                        wg_desc.param_addr   <= param_addr;
                        wg_desc.desc_root    <= desc_root;
                        wg_desc.shader_type  <= SHADER_TYPE_FS;
                        wg_desc.num_waves    <= x"1";
                        wg_desc.max_regs     <= "010000";
                        wg_desc.entry_pc     <= (others => '0');
                        wg_desc.shared_bytes <= (others => '0');
                        wg_desc.wg_id_x      <= quads(0).x;
                        wg_desc.wg_id_y      <= quads(0).y;
                        wg_desc.wg_id_z      <= (others => '0');
                        wg_desc.group_x      <= std_logic_vector(to_unsigned(QUADS_PER_WAVE * 4, 16));
                        wg_desc.group_y      <= x"0001";
                        wg_desc.group_z      <= x"0001";

                        wg_valid <= '1';
                        state    <= FD_WAIT_ACK;

                    when FD_WAIT_ACK =>
                        in_ready <= '0';
                        if wg_valid = '1' and wg_ready = '1' then
                            wg_valid <= '0';
                            done     <= '1';
                            quad_cnt <= (others => '0');
                            state    <= FD_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
