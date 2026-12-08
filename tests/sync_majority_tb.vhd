library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.flexray_reference.all;

entity sync_majority_tb is end entity;
architecture test of sync_majority_tb is
  signal clk : std_ulogic := '0';
  signal rst : std_ulogic := '1';
  signal clean_rx, noisy_rx : std_ulogic := '1';
  signal invert_rx : std_ulogic := '0';
  signal tx_clean, tx_noisy, tx_vote, tx_split : std_ulogic;
  signal override_clean, override_noisy, override_vote, override_split : std_ulogic;
  signal flags_noisy, flags_vote, flags_split : std_ulogic_vector(7 downto 0);
  signal output_vote, output_split : std_ulogic;
  signal ready_vote, ready_split : std_ulogic;
  signal msg_vote, msg_split : work.flexray.message;
  signal losses_noisy, losses_vote : natural := 0;
  signal compare_active : boolean := false;
  signal output_mismatch, phase_mismatch : natural := 0;
begin
  clk<=not clk after 6.25 ns;
  noisy_rx<=clean_rx xor invert_rx;
  reference : entity work.build5_torque_intercept
    port map(clk=>clk,rst=>rst,rx=>clean_rx,torque=>std_ulogic_vector(to_unsigned(9000,14)),
      sign=>"010000000",enable=>'1',tx=>tx_clean,override=>override_clean,sync_debug=>open,
      diag_event_flags=>open,diag_event_context=>open);
  one_sample : entity work.build5_torque_intercept
    port map(clk=>clk,rst=>rst,rx=>noisy_rx,torque=>std_ulogic_vector(to_unsigned(9000,14)),
      sign=>"010000000",enable=>'1',tx=>tx_noisy,override=>override_noisy,sync_debug=>open,
      diag_event_flags=>flags_noisy,diag_event_context=>open);
  three_sample : entity work.flexray_torque_intercept
    port map(clk=>clk,rst=>rst,rx=>noisy_rx,torque=>std_ulogic_vector(to_unsigned(9000,14)),
      sign=>"010000000",enable=>'1',tx=>tx_vote,override=>override_vote,sync_debug=>open,
      diag_event_flags=>flags_vote,diag_event_context=>open);
  split_sample : entity work.split_crc_intercept
    port map(clk=>clk,rst=>rst,rx=>noisy_rx,torque=>std_ulogic_vector(to_unsigned(9000,14)),
      sign=>"010000000",enable=>'1',tx=>tx_split,override=>override_split,sync_debug=>open,
      diag_event_flags=>flags_split,diag_event_context=>open);
  output_vote<=tx_vote when override_vote='1' else noisy_rx;
  output_split<=tx_split when override_split='1' else noisy_rx;
  monitor_vote : entity work.flexray_rx generic map (ROBUST_SAMPLING=>true) port map(clk=>clk,rst=>rst,rx=>output_vote,msg=>msg_vote,ready=>ready_vote);
  monitor_split : entity work.flexray_rx generic map (ROBUST_SAMPLING=>true) port map(clk=>clk,rst=>rst,rx=>output_split,msg=>msg_split,ready=>ready_split);

  monitor : process(clk)
    variable reference_output, candidate_output : std_ulogic;
  begin
    if falling_edge(clk) then
      if rst='1' then losses_noisy<=0; losses_vote<=0; output_mismatch<=0; phase_mismatch<=0;
      else
        if flags_noisy(4 downto 0)/="00000" then losses_noisy<=losses_noisy+1; end if;
        if flags_vote(4 downto 0)/="00000" then losses_vote<=losses_vote+1; end if;
        if compare_active then
          if override_clean='1' then reference_output:=tx_clean; else reference_output:=clean_rx; end if;
          if override_vote='1' then candidate_output:=tx_vote; else candidate_output:=noisy_rx; end if;
          if candidate_output/=reference_output and override_vote='1' then output_mismatch<=output_mismatch+1; end if;
          if override_clean/=override_vote then phase_mismatch<=phase_mismatch+1; end if;
        end if;
      end if;
    end if;
  end process;

  stimuli : process
    variable pulse : time;
    variable trials, old_losses, split_rejects : natural := 0;
    type bytes_t is array(natural range <>) of natural;
    constant targets : bytes_t := (1,15,16,0,14,17,24);
  begin
    for target in targets'range loop
      for bit_position in 0 to 7 loop
        for phase in 0 to 5 loop
          rst<='1'; invert_rx<='0'; clean_rx<='1'; compare_active<=false;
          wait for 2 us; rst<='0'; wait for 3 us;
          send_frame(clean_rx,31,0); wait for 5 us;
          pulse:=6 us + targets(target)*1 us + (bit_position+2)*100 ns + 25 ns + phase*6.25 ns;
          invert_rx<=transport '1' after pulse, '0' after pulse+8 ns;
          compare_active<=true;
          send_frame(clean_rx,31,4); wait for 5 us;
          compare_active<=false;
          assert losses_vote=0 report "Majority sync dropped on an isolated glitch" severity failure;
          assert phase_mismatch=0 report "Majority sampling shifted the output override" severity failure;
          assert output_mismatch=0 report "Majority receiver changed the transmitted clean-reference waveform" severity failure;
          assert ready_vote='1' report "Majority output CRC failed" severity failure;
          trials:=trials+1;
          old_losses:=old_losses+losses_noisy;
          if ready_split='0' then split_rejects:=split_rejects+1; end if;
        end loop;
      end loop;
    end loop;
    report "GLITCH_RESULT trials=" & natural'image(trials) & " one_sample_losses=" & natural'image(old_losses) &
      " majority_losses=0 decode_only_crc_failures=" & natural'image(split_rejects);
    assert split_rejects>0 report "Control did not exercise split CRC sampling" severity failure;
    assert old_losses>0 report "Noise did not exercise original sample" severity failure;
    report "TEST_SUMMARY sync_majority failures=0";
    std.env.finish;
  end process;
  process begin wait for 35 ms; assert false report "Glitch test timeout" severity failure; end process;
end architecture;