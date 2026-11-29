-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- gfx_prim_assembly.vhd
-- Standard: VHDL-2008
-- Primitive assembly: reads vertex positions from a local buffer and
-- assembles triangles (TRI_LIST mode).  Vertex positions are written
-- via vtx_wr port (e.g. from VS output DMA).  Each vertex is 128 bits
-- packed as {w[127:96], z[95:64], y[63:32], x[31:0]}.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_gfx_pkg.all;
use work.safe_numeric_pkg.all;

entity gfx_prim_assembly is
    port (
        clk           : in  std_logic;
        rst           : in  std_logic;
        -- Control
        start         : in  std_logic;
        vertex_count  : in  std_logic_vector(31 downto 0);
        topology      : in  std_logic;  -- 0=TRI_LIST
        -- Vertex position buffer write port (4 floats per vertex: x,y,z,w)
        vtx_wr_valid  : in  std_logic;
        vtx_wr_idx    : in  std_logic_vector(9 downto 0);  -- up to 1024 vertices
        vtx_wr_data   : in  std_logic_vector(127 downto 0); -- x,y,z,w packed
        -- Triangle output to tri_setup
        out_valid     : out std_logic;
        out_x0, out_y0 : out std_logic_vector(31 downto 0);
        out_x1, out_y1 : out std_logic_vector(31 downto 0);
        out_x2, out_y2 : out std_logic_vector(31 downto 0);
        out_z0, out_z1, out_z2 : out std_logic_vector(31 downto 0);
        out_w0, out_w1, out_w2 : out std_logic_vector(31 downto 0);
        out_tri_id    : out std_logic_vector(15 downto 0);
        out_ready     : in  std_logic;
        -- Status
        done          : out std_logic;
        busy          : out std_logic
    );
end entity gfx_prim_assembly;

architecture rtl of gfx_prim_assembly is

    constant VTX_BUF_DEPTH : positive := 1024;

    type vtx_buf_t is array (0 to VTX_BUF_DEPTH - 1)
        of std_logic_vector(127 downto 0);
    signal vtx_buf : vtx_buf_t := (others => (others => '0'));

    type pa_state_t is (PA_IDLE, PA_LOAD0, PA_LOAD1, PA_LOAD2, PA_EMIT_TRI, PA_DONE);
    signal state : pa_state_t := PA_IDLE;

    -- Latched control
    signal vtx_count_r : unsigned(31 downto 0) := (others => '0');
    signal topo_r      : std_logic := '0';

    -- Triangle iteration
    signal tri_idx     : unsigned(15 downto 0) := (others => '0');
    signal num_tris    : unsigned(31 downto 0) := (others => '0');

    -- Vertex read addresses
    signal v0_idx      : unsigned(9 downto 0) := (others => '0');
    signal v1_idx      : unsigned(9 downto 0) := (others => '0');
    signal v2_idx      : unsigned(9 downto 0) := (others => '0');

    -- Latched vertex data
    signal v0_data     : std_logic_vector(127 downto 0) := (others => '0');
    signal v1_data     : std_logic_vector(127 downto 0) := (others => '0');
    signal v2_data     : std_logic_vector(127 downto 0) := (others => '0');

    -- Output register
    signal out_valid_r : std_logic := '0';

begin

    out_valid <= out_valid_r;

    -- Vertex buffer write port
    process(clk)
    begin
        if rising_edge(clk) then
            if vtx_wr_valid = '1' then
                vtx_buf(safe_to_nat(unsigned(vtx_wr_idx))) <= vtx_wr_data;
            end if;
        end if;
    end process;

    -- Main FSM
    process(clk)
        variable base_vtx : unsigned(31 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= PA_IDLE;
                out_valid_r <= '0';
                done        <= '0';
                busy        <= '0';
                tri_idx     <= (others => '0');
                num_tris    <= (others => '0');
                vtx_count_r <= (others => '0');
                topo_r      <= '0';
                v0_data     <= (others => '0');
                v1_data     <= (others => '0');
                v2_data     <= (others => '0');
                v0_idx      <= (others => '0');
                v1_idx      <= (others => '0');
                v2_idx      <= (others => '0');
                out_x0      <= (others => '0');
                out_y0      <= (others => '0');
                out_x1      <= (others => '0');
                out_y1      <= (others => '0');
                out_x2      <= (others => '0');
                out_y2      <= (others => '0');
                out_z0      <= (others => '0');
                out_z1      <= (others => '0');
                out_z2      <= (others => '0');
                out_w0      <= (others => '0');
                out_w1      <= (others => '0');
                out_w2      <= (others => '0');
                out_tri_id  <= (others => '0');
            else
                -- Default: clear pulses
                done <= '0';

                case state is
                    -----------------------------------------------------------
                    when PA_IDLE =>
                        out_valid_r <= '0';
                        busy        <= '0';

                        if start = '1' then
                            vtx_count_r <= unsigned(vertex_count);
                            topo_r      <= topology;
                            -- TRI_LIST: num_tris = vertex_count / 3
                            num_tris <= unsigned(vertex_count) / 3;
                            tri_idx  <= (others => '0');
                            busy     <= '1';
                            state    <= PA_LOAD0;
                        end if;

                    -----------------------------------------------------------
                    -- Read vertex 0 of current triangle
                    -----------------------------------------------------------
                    when PA_LOAD0 =>
                        if tri_idx < num_tris(15 downto 0) then
                            -- TRI_LIST: base vertex = tri_idx * 3
                            base_vtx := resize(tri_idx, 32) * 3;
                            v0_idx   <= base_vtx(9 downto 0);
                            v1_idx   <= resize(base_vtx(9 downto 0) + 1, 10);
                            v2_idx   <= resize(base_vtx(9 downto 0) + 2, 10);
                            -- SRAM read: one cycle latency
                            v0_data <= vtx_buf(safe_to_nat(base_vtx(9 downto 0)));
                            state   <= PA_LOAD1;
                        else
                            state <= PA_DONE;
                        end if;

                    -----------------------------------------------------------
                    -- Read vertex 1
                    -----------------------------------------------------------
                    when PA_LOAD1 =>
                        v1_data <= vtx_buf(safe_to_nat(v1_idx));
                        state   <= PA_LOAD2;

                    -----------------------------------------------------------
                    -- Read vertex 2
                    -----------------------------------------------------------
                    when PA_LOAD2 =>
                        v2_data <= vtx_buf(safe_to_nat(v2_idx));
                        state   <= PA_EMIT_TRI;

                    -----------------------------------------------------------
                    -- Emit triangle
                    -----------------------------------------------------------
                    when PA_EMIT_TRI =>
                        out_valid_r <= '1';
                        -- Unpack: {w[127:96], z[95:64], y[63:32], x[31:0]}
                        out_x0 <= v0_data( 31 downto   0);
                        out_y0 <= v0_data( 63 downto  32);
                        out_z0 <= v0_data( 95 downto  64);
                        out_w0 <= v0_data(127 downto  96);
                        out_x1 <= v1_data( 31 downto   0);
                        out_y1 <= v1_data( 63 downto  32);
                        out_z1 <= v1_data( 95 downto  64);
                        out_w1 <= v1_data(127 downto  96);
                        out_x2 <= v2_data( 31 downto   0);
                        out_y2 <= v2_data( 63 downto  32);
                        out_z2 <= v2_data( 95 downto  64);
                        out_w2 <= v2_data(127 downto  96);
                        out_tri_id <= std_logic_vector(tri_idx);

                        -- Registered valid handshake
                        if out_valid_r = '1' and out_ready = '1' then
                            out_valid_r <= '0';
                            tri_idx     <= tri_idx + 1;
                            state       <= PA_LOAD0;
                        end if;

                    -----------------------------------------------------------
                    when PA_DONE =>
                        out_valid_r <= '0';
                        done        <= '1';
                        busy        <= '0';
                        state       <= PA_IDLE;

                end case;
            end if;
        end if;
    end process;

end architecture rtl;
