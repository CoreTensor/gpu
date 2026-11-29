-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_tile_ctrl.vhd
-- Standard: VHDL-2008
-- Tile lifecycle FSM.
-- States: TC_IDLE, TC_CLEAR, TC_PROCESS, TC_WAIT_DONE, TC_FLUSH, TC_NEXT.
-- Controls tile_buffer clear/flush, manages double-buffer swap,
-- tracks tile x,y within the renderpass viewport.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_gfx_pkg.all;

entity gfx_tile_ctrl is
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;

        -- Start tiling the renderpass
        start        : in  std_logic;

        -- Renderpass descriptor (viewport dimensions, etc.)
        rp_desc      : in  renderpass_desc_t;

        -- Current tile position
        tile_x       : out std_logic_vector(15 downto 0);
        tile_y       : out std_logic_vector(15 downto 0);

        -- Tile buffer clear control
        clear_start  : out std_logic;
        clear_done   : in  std_logic;

        -- Tile buffer flush control
        flush_start  : out std_logic;
        flush_done   : in  std_logic;

        -- Double-buffer select: toggles per tile
        buf_sel      : out std_logic;

        -- High while processing fragments for current tile
        processing   : out std_logic;

        -- All tiles in the viewport have been processed
        all_done     : out std_logic
    );
end entity gfx_tile_ctrl;

architecture rtl of gfx_tile_ctrl is

    type state_t is (TC_IDLE, TC_CLEAR, TC_PROCESS, TC_WAIT_DONE,
                     TC_FLUSH, TC_NEXT);
    signal state : state_t := TC_IDLE;

    signal tx      : unsigned(15 downto 0) := (others => '0');
    signal ty      : unsigned(15 downto 0) := (others => '0');
    signal buf_r   : std_logic := '0';

    -- Computed tile grid dimensions (ceil(width/TILE_W), ceil(height/TILE_H))
    signal tiles_x : unsigned(15 downto 0) := (others => '0');
    signal tiles_y : unsigned(15 downto 0) := (others => '0');

    -- Registered renderpass descriptor
    signal rp_r : renderpass_desc_t := RENDERPASS_DESC_INIT;

begin

    tile_x  <= std_logic_vector(tx);
    tile_y  <= std_logic_vector(ty);
    buf_sel <= buf_r;

    process(clk)
        variable vp_w, vp_h : unsigned(15 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= TC_IDLE;
                tx          <= (others => '0');
                ty          <= (others => '0');
                buf_r       <= '0';
                tiles_x     <= (others => '0');
                tiles_y     <= (others => '0');
                rp_r        <= RENDERPASS_DESC_INIT;
                clear_start <= '0';
                flush_start <= '0';
                processing  <= '0';
                all_done    <= '0';
            else
                -- Pulse defaults
                clear_start <= '0';
                flush_start <= '0';
                all_done    <= '0';

                case state is
                    when TC_IDLE =>
                        processing <= '0';
                        if start = '1' then
                            rp_r <= rp_desc;
                            -- Compute tile grid: ceil(width / TILE_W)
                            vp_w := unsigned(rp_desc.width);
                            vp_h := unsigned(rp_desc.height);
                            tiles_x <= resize(
                                (vp_w + to_unsigned(TILE_W - 1, 16)) / to_unsigned(TILE_W, 16),
                                16);
                            tiles_y <= resize(
                                (vp_h + to_unsigned(TILE_H - 1, 16)) / to_unsigned(TILE_H, 16),
                                16);
                            tx    <= (others => '0');
                            ty    <= (others => '0');
                            state <= TC_CLEAR;
                            clear_start <= '1';
                        end if;

                    when TC_CLEAR =>
                        processing <= '0';
                        if clear_done = '1' then
                            state <= TC_PROCESS;
                        end if;

                    when TC_PROCESS =>
                        -- Signal that this tile is ready for fragment processing
                        processing <= '1';
                        -- External logic drives the transition to TC_WAIT_DONE
                        -- by deasserting start or through a separate done signal.
                        -- For now, we auto-advance after one cycle to allow
                        -- the testbench to drive the flow.
                        state <= TC_WAIT_DONE;

                    when TC_WAIT_DONE =>
                        processing <= '0';
                        -- Initiate flush of this tile's back buffer to FB
                        flush_start <= '1';
                        state       <= TC_FLUSH;

                    when TC_FLUSH =>
                        processing <= '0';
                        if flush_done = '1' then
                            state <= TC_NEXT;
                        end if;

                    when TC_NEXT =>
                        processing <= '0';
                        -- Toggle double-buffer
                        buf_r <= not buf_r;
                        -- Advance to next tile
                        if tx + 1 < tiles_x then
                            tx    <= tx + 1;
                            state <= TC_CLEAR;
                            clear_start <= '1';
                        elsif ty + 1 < tiles_y then
                            tx    <= (others => '0');
                            ty    <= ty + 1;
                            state <= TC_CLEAR;
                            clear_start <= '1';
                        else
                            -- All tiles done
                            all_done <= '1';
                            state    <= TC_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;

end architecture rtl;
