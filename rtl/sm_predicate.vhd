-- SPDX-FileCopyrightText: 2026 CoreTensor Inc.
-- SPDX-License-Identifier: CERN-OHL-S-2.0
--
-- sm_predicate.vhd
-- Standard: VHDL-2008
-- GPU SM predicate register file and SREG logic
-- Provides per-wave predicate storage, predicate ALU, branch divergence,
-- and special register read-out for the compute pipeline.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.gpu_isa_pkg.all;
use work.gpu_pkg.all;
use work.gpu_types_gen_pkg.all;
use work.gpu_types_pkg.all;

entity sm_predicate is
    generic (
        NUM_LANES : positive := 16;
        NUM_WAVES : positive := 16;
        NUM_PREDS : positive := 4     -- p0..p3
    );
    port (
        clk             : in  std_logic;
        rst             : in  std_logic;

        -- Predicate read (combinational)
        rd_wave         : in  std_logic_vector(3 downto 0);
        rd_pred_idx     : in  std_logic_vector(1 downto 0);
        rd_pred         : out std_logic_vector(NUM_LANES-1 downto 0);

        -- Predicate write from CMP result
        wr_valid        : in  std_logic;
        wr_wave         : in  std_logic_vector(3 downto 0);
        wr_pred_idx     : in  std_logic_vector(1 downto 0);
        wr_data         : in  std_logic_vector(NUM_LANES-1 downto 0);
        wr_exec         : in  std_logic_vector(NUM_LANES-1 downto 0);

        -- Predicate ALU (PAND/POR/PXOR/PNOT/PMOV)
        palu_valid      : in  std_logic;
        palu_wave       : in  std_logic_vector(3 downto 0);
        palu_op         : in  std_logic_vector(7 downto 0);
        palu_pd         : in  std_logic_vector(1 downto 0);
        palu_pa         : in  std_logic_vector(1 downto 0);
        palu_pb         : in  std_logic_vector(1 downto 0);

        -- PBRA output (for branch divergence)
        pbra_valid      : in  std_logic;
        pbra_wave       : in  std_logic_vector(3 downto 0);
        pbra_pred       : in  std_logic_vector(1 downto 0);
        pbra_exec       : in  std_logic_vector(NUM_LANES-1 downto 0);
        pbra_taken      : out std_logic_vector(NUM_LANES-1 downto 0);
        pbra_fall       : out std_logic_vector(NUM_LANES-1 downto 0);
        pbra_all_taken  : out std_logic;
        pbra_all_fall   : out std_logic;

        -- SREG interface (combinational)
        sreg_valid      : in  std_logic;
        sreg_idx        : in  std_logic_vector(5 downto 0);
        sreg_wg_id_x   : in  std_logic_vector(15 downto 0);
        sreg_wg_id_y   : in  std_logic_vector(15 downto 0);
        sreg_wg_id_z   : in  std_logic_vector(15 downto 0);
        sreg_group_x   : in  std_logic_vector(15 downto 0);
        sreg_group_y   : in  std_logic_vector(15 downto 0);
        sreg_group_z   : in  std_logic_vector(15 downto 0);
        sreg_desc_root  : in  std_logic_vector(31 downto 0);
        sreg_param_lo   : in  std_logic_vector(31 downto 0);
        sreg_param_hi   : in  std_logic_vector(31 downto 0);
        sreg_data       : out std_logic_vector(NUM_LANES*32-1 downto 0)
    );
end entity sm_predicate;

architecture rtl of sm_predicate is

    ---------------------------------------------------------------------------
    -- Predicate Storage
    ---------------------------------------------------------------------------
    type pred_array_t is array (0 to NUM_WAVES * NUM_PREDS - 1)
        of std_logic_vector(NUM_LANES-1 downto 0);
    signal preds : pred_array_t := (others => (others => '0'));

    -- Zero constant for comparisons
    constant LANES_ZERO : std_logic_vector(NUM_LANES-1 downto 0) := (others => '0');

begin

    ---------------------------------------------------------------------------
    -- Predicate Read (combinational)
    ---------------------------------------------------------------------------
    rd_pred <= preds(safe_to_int(rd_wave) * NUM_PREDS + safe_to_int(rd_pred_idx));

    ---------------------------------------------------------------------------
    -- Predicate Write + Predicate ALU (clocked)
    ---------------------------------------------------------------------------
    p_write : process(clk)
        variable wr_idx   : natural;
        variable dest_idx : natural;
        variable pa_val   : std_logic_vector(NUM_LANES-1 downto 0);
        variable pb_val   : std_logic_vector(NUM_LANES-1 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                preds <= (others => (others => '0'));
            else
                -- CMP write: masked by exec
                if wr_valid = '1' then
                    wr_idx := safe_to_int(wr_wave) * NUM_PREDS
                            + safe_to_int(wr_pred_idx);
                    for i in 0 to NUM_LANES-1 loop
                        if wr_exec(i) = '1' then
                            preds(wr_idx)(i) <= wr_data(i);
                        end if;
                    end loop;
                end if;

                -- Predicate ALU
                if palu_valid = '1' then
                    dest_idx := safe_to_int(palu_wave) * NUM_PREDS
                              + safe_to_int(palu_pd);
                    pa_val := preds(safe_to_int(palu_wave) * NUM_PREDS
                                  + safe_to_int(palu_pa));
                    pb_val := preds(safe_to_int(palu_wave) * NUM_PREDS
                                  + safe_to_int(palu_pb));

                    case palu_op is
                        when ISA_PAND =>
                            preds(dest_idx) <= pa_val and pb_val;
                        when ISA_POR =>
                            preds(dest_idx) <= pa_val or pb_val;
                        when ISA_PXOR =>
                            preds(dest_idx) <= pa_val xor pb_val;
                        when ISA_PNOT =>
                            preds(dest_idx) <= not pa_val;
                        when ISA_PMOV =>
                            preds(dest_idx) <= pa_val;
                        when others =>
                            null;
                    end case;
                end if;
            end if;
        end if;
    end process p_write;

    ---------------------------------------------------------------------------
    -- PBRA (combinational)
    ---------------------------------------------------------------------------
    p_pbra : process(pbra_valid, pbra_wave, pbra_pred, pbra_exec, preds)
        variable pred_val : std_logic_vector(NUM_LANES-1 downto 0);
        variable taken_v  : std_logic_vector(NUM_LANES-1 downto 0);
        variable fall_v   : std_logic_vector(NUM_LANES-1 downto 0);
    begin
        taken_v := (others => '0');
        fall_v  := (others => '0');
        pbra_all_taken <= '0';
        pbra_all_fall  <= '0';

        if pbra_valid = '1' then
            pred_val := preds(safe_to_int(pbra_wave) * NUM_PREDS
                            + safe_to_int(pbra_pred));
            taken_v := pred_val and pbra_exec;
            fall_v  := (not pred_val) and pbra_exec;

            if fall_v = LANES_ZERO then
                pbra_all_taken <= '1';
            end if;
            if taken_v = LANES_ZERO then
                pbra_all_fall <= '1';
            end if;
        end if;

        pbra_taken <= taken_v;
        pbra_fall  <= fall_v;
    end process p_pbra;

    ---------------------------------------------------------------------------
    -- SREG (combinational)
    ---------------------------------------------------------------------------
    p_sreg : process(sreg_valid, sreg_idx, sreg_wg_id_x, sreg_wg_id_y,
                     sreg_wg_id_z, sreg_group_x, sreg_group_y, sreg_group_z,
                     sreg_desc_root, sreg_param_lo, sreg_param_hi)
        variable idx     : integer;
        variable val32   : std_logic_vector(31 downto 0);
        variable gx_prod : unsigned(31 downto 0);
        variable gy_prod : unsigned(31 downto 0);
        variable gz_prod : unsigned(31 downto 0);
    begin
        sreg_data <= (others => '0');

        if sreg_valid = '1' then
            idx := safe_to_int(sreg_idx);

            -- Pre-compute group_id * group_size products for GLOBAL_*
            gx_prod := unsigned(sreg_wg_id_x) * unsigned(sreg_group_x);
            gy_prod := unsigned(sreg_wg_id_y) * unsigned(sreg_group_y);
            gz_prod := unsigned(sreg_wg_id_z) * unsigned(sreg_group_z);

            for lane in 0 to NUM_LANES-1 loop
                if idx = 0 then         -- SREG_LANE_ID
                    val32 := std_logic_vector(to_unsigned(lane, 32));
                elsif idx = 1 then      -- SREG_LOCAL_X (simplified: lane_id)
                    val32 := std_logic_vector(to_unsigned(lane, 32));
                elsif idx = 2 then      -- SREG_LOCAL_Y (simplified: 0)
                    val32 := (others => '0');
                elsif idx = 3 then      -- SREG_LOCAL_Z (simplified: 0)
                    val32 := (others => '0');
                elsif idx = 4 then      -- SREG_GROUP_X
                    val32 := std_logic_vector(resize(unsigned(sreg_wg_id_x), 32));
                elsif idx = 5 then      -- SREG_GROUP_Y
                    val32 := std_logic_vector(resize(unsigned(sreg_wg_id_y), 32));
                elsif idx = 6 then      -- SREG_GROUP_Z
                    val32 := std_logic_vector(resize(unsigned(sreg_wg_id_z), 32));
                elsif idx = 7 then      -- SREG_GLOBAL_X
                    val32 := std_logic_vector(gx_prod
                             + to_unsigned(lane, 32));
                elsif idx = 8 then      -- SREG_GLOBAL_Y
                    val32 := std_logic_vector(gy_prod);
                elsif idx = 9 then      -- SREG_GLOBAL_Z
                    val32 := std_logic_vector(gz_prod);
                elsif idx = 10 then     -- SREG_DESC_ROOT
                    val32 := sreg_desc_root;
                elsif idx = 11 then     -- SREG_PARAM_LO
                    val32 := sreg_param_lo;
                elsif idx = 12 then     -- SREG_PARAM_HI
                    val32 := sreg_param_hi;
                else
                    val32 := (others => '0');
                end if;

                sreg_data(lane*32+31 downto lane*32) <= val32;
            end loop;
        end if;
    end process p_sreg;

end architecture rtl;
