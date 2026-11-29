-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_vertex_dispatch.vhd
-- Standard: VHDL-2008
-- Vertex dispatch: generates vertex shader waves for a draw call.
-- For each draw, dispatches ceil(vertex_count/16) workgroups with
-- shader_type=SHADER_TYPE_VS.  Each wave covers 16 lanes.
-- SREG_VERTEX_ID = first_vertex + wave*16 + lane_id.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;
use work.gpu_types_pkg.all;

entity gfx_vertex_dispatch is
    port (
        clk           : in  std_logic;
        rst           : in  std_logic;
        -- Input draw command
        draw_valid    : in  std_logic;
        draw_desc     : in  draw_desc_t;
        draw_ready    : out std_logic;
        -- Workgroup output to SM
        wg_valid      : out std_logic;
        wg_desc       : out workgroup_desc_t;
        wg_ready      : in  std_logic;
        -- Done signal
        done          : out std_logic;
        busy          : out std_logic
    );
end entity gfx_vertex_dispatch;

architecture rtl of gfx_vertex_dispatch is

    type vd_state_t is (VD_IDLE, VD_GEN_WAVE, VD_DONE);
    signal state : vd_state_t := VD_IDLE;

    -- Latched draw descriptor
    signal dd          : draw_desc_t := DRAW_DESC_INIT;

    -- Wave generation
    signal num_waves   : unsigned(15 downto 0) := (others => '0');
    signal wave_idx    : unsigned(15 downto 0) := (others => '0');

    -- Output registers
    signal draw_ready_r : std_logic := '0';
    signal wg_valid_r   : std_logic := '0';
    signal wg_desc_r    : workgroup_desc_t := WORKGROUP_DESC_INIT;
    signal done_r       : std_logic := '0';

begin

    draw_ready <= draw_ready_r;
    wg_valid   <= wg_valid_r;
    wg_desc    <= wg_desc_r;
    done       <= done_r;

    process(clk)
        variable vtx_cnt : unsigned(31 downto 0);
        variable nw      : unsigned(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= VD_IDLE;
                draw_ready_r <= '0';
                wg_valid_r  <= '0';
                wg_desc_r   <= WORKGROUP_DESC_INIT;
                done_r      <= '0';
                busy        <= '0';
                dd          <= DRAW_DESC_INIT;
                num_waves   <= (others => '0');
                wave_idx    <= (others => '0');
            else
                -- Default: clear pulses
                draw_ready_r <= '0';
                done_r       <= '0';

                case state is
                    -----------------------------------------------------------
                    when VD_IDLE =>
                        wg_valid_r <= '0';
                        busy       <= '0';

                        if draw_valid = '1' then
                            -- Latch draw descriptor
                            dd <= draw_desc;
                            -- Compute num_waves = ceil(vertex_count / 16)
                            vtx_cnt := unsigned(draw_desc.vertex_count);
                            nw := (vtx_cnt + to_unsigned(GPU_LANES - 1, 32))
                                  / to_unsigned(GPU_LANES, 32);
                            num_waves <= nw(15 downto 0);
                            wave_idx  <= (others => '0');
                            busy      <= '1';
                            state     <= VD_GEN_WAVE;
                        end if;

                    -----------------------------------------------------------
                    when VD_GEN_WAVE =>
                        -- Present current wave workgroup descriptor
                        wg_valid_r            <= '1';
                        wg_desc_r.wg_id_x     <= std_logic_vector(wave_idx);
                        wg_desc_r.wg_id_y     <= (others => '0');
                        wg_desc_r.wg_id_z     <= (others => '0');
                        wg_desc_r.kernel_addr  <= dd.vs_addr;
                        wg_desc_r.param_addr   <= dd.param_addr;
                        wg_desc_r.desc_root    <= dd.desc_root;
                        wg_desc_r.group_x      <= std_logic_vector(to_unsigned(GPU_LANES, 16));
                        wg_desc_r.group_y      <= x"0001";
                        wg_desc_r.group_z      <= x"0001";
                        wg_desc_r.max_regs     <= (others => '0');
                        wg_desc_r.shared_bytes <= (others => '0');
                        wg_desc_r.entry_pc     <= dd.vs_addr(31 downto 0);
                        wg_desc_r.num_waves    <= x"1"; -- 1 wave per workgroup
                        wg_desc_r.shader_type  <= SHADER_TYPE_VS;

                        -- Registered valid handshake
                        if wg_valid_r = '1' and wg_ready = '1' then
                            wg_valid_r <= '0';
                            if (wave_idx + 1) < num_waves then
                                wave_idx <= wave_idx + 1;
                            else
                                state <= VD_DONE;
                            end if;
                        end if;

                    -----------------------------------------------------------
                    when VD_DONE =>
                        wg_valid_r   <= '0';
                        done_r       <= '1';
                        draw_ready_r <= '1';
                        busy         <= '0';
                        state        <= VD_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
