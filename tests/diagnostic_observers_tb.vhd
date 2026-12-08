library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.flexray_reference.all;
use work.can_reference.all;

entity diagnostic_observers_tb is end entity;

architecture test of diagnostic_observers_tb is
  -- Scale CAN and its bit time together to exercise real watchdog counts
  -- without running several hundred milliseconds of the FlexRay clock.
  constant CAN_BIT : time := 250 ns;
  signal fr_clk, can_clk : std_ulogic := '0';
  signal rst : std_ulogic := '1';
  signal fr_rx, peer : std_ulogic := '1';
  signal can_tx, can_bus : std_ulogic;
  signal fr_flags : std_ulogic_vector(7 downto 0);
  signal fr_context : std_ulogic_vector(47 downto 0);
  signal can_event : std_ulogic_vector(55 downto 0);
  signal can_counts : std_ulogic_vector(79 downto 0);
  signal valid : std_ulogic;
  signal report_data : std_ulogic_vector(78 downto 0);
  signal received_events : natural := 0;
  signal seen_source5, seen_can_counts, seen_health, seen_raw_crc, seen_totals : boolean := false;
  signal retained_count : natural := 0;
  type byte_list is array (natural range <>) of std_ulogic_vector(7 downto 0);
  constant EXPECTED : byte_list := (x"01", x"04", x"08", x"10", x"80", x"40");
  constant EVENT_SEQUENCES : byte_list := (x"03", x"05", x"07", x"09", x"0A", x"0B");

  function app_crc(data : std_ulogic_vector(31 downto 0)) return std_ulogic_vector is
    variable crc : std_ulogic_vector(7 downto 0) := x"00";
  begin
    for i in data'range loop
      if (crc(7) xor data(i)) = '1' then crc := (crc(6 downto 0) & '0') xor x"1D";
      else crc := crc(6 downto 0) & '0'; end if;
    end loop;
    return crc xor x"CC";
  end function;
begin
  fr_clk <= not fr_clk after 6.25 ns;
  can_clk <= not can_clk after 15625 ps;
  rst <= '0' after 2 us;
  can_bus <= peer and can_tx;

  fr : entity work.flexray_torque_intercept
    generic map (SYNC_TIMEOUT_CYCLES=>48000)
    port map (clk=>fr_clk, rst=>rst, rx=>fr_rx, torque=>(others=>'0'), sign=>(others=>'0'),
      enable=>'0', tx=>open, override=>open, sync_debug=>open,
      diag_event_flags=>fr_flags, diag_event_context=>fr_context);
  receiver : entity work.joystick_decoder
    port map (clk=>can_clk, rst=>rst, rx=>can_bus, tx=>can_tx, torque=>open, sign=>open,
      enable=>open, enCan=>open, relay=>open, debug=>open, diag_event=>can_event, diag_rx_counts=>can_counts);
  reports : entity work.flexray_log_can_diagnostics
    generic map (ENABLED=>true, EXTENDED_DIAGNOSTICS=>true, OBSERVATION_INPUTS=>true,
      EVENT_QUEUE_DEPTH=>16, PERIOD_CYCLES=>160000)
    port map (src_clk=>fr_clk, dst_clk=>can_clk, rst=>rst, stats=>(others=>'0'),
      event_flags=>fr_flags, event_context=>fr_context, can_event=>can_event,
      can_rx_counts=>can_counts, original_stats=>x"001200000005",
      m_valid=>valid, m_ready=>'1', m_data=>report_data, dropped_full=>open, dropped_stale=>open);

  process
    variable start : time;
  begin
    wait for 20 us;
    start := now;
    send_frame(fr_rx, 31, 0);
    wait for start + 600 us - now;
    -- Its valid reference and the nominal expiry occur on the same edge.
    send_frame(fr_rx, 31, 4);
    wait for 5 us;
    send_frame(fr_rx, 31, 8, bad_crc=>true);
    wait for 5 us;
    send_frame(fr_rx, 31, 12);
    wait for 5 us;
    send_frame(fr_rx, 31, 16, bad_header_crc=>true);
    wait for 5 us;
    send_frame(fr_rx, 31, 20);
    wait for 5 us;
    send_frame(fr_rx, 31, 24, payload_words=>12);
    wait for 5 us;
    send_frame(fr_rx, 31, 28);
    wait for 5 us;
    send_frame(fr_rx, 31, 32, neutral=>false, message_counter=>7);
    wait for 5 us;
    send_frame(fr_rx, 31, 36);
    wait;
  end process;

  process
    procedure send_can(id, counter, dlc : natural; corrupt : boolean := false) is
      variable message : work.can.message;
      variable wire : wire_frame;
    begin
      message.id := std_ulogic_vector(to_unsigned(id,11));
      message.len := std_ulogic_vector(to_unsigned(dlc,4));
      message.dat := x"00" & std_ulogic_vector(to_unsigned(counter,8)) & x"000000008900";
      message.dat(63 downto 56) := app_crc(message.dat(55 downto 24));
      if corrupt then message.dat(56) := not message.dat(56); end if;
      wire := encode(message);
      for bit_index in 0 to wire.count-1 loop
        peer <= wire.bits(bit_index);
        wait for CAN_BIT;
      end loop;
      peer <= '1';
      wait for 14*CAN_BIT;
    end procedure;
  begin
    wait for 20 us;
    send_can(16#1F9#, 1, 8);
    send_can(16#1F9#, 1, 8);
    send_can(16#1F9#, 2, 7);
    send_can(16#1F9#, 2, 8, true);
    send_can(16#1F0#, 3, 8);
    send_can(16#1F0#, 4, 7);
    send_can(16#1F0#, 4, 8, true);
    wait;
  end process;

  process(can_clk)
    variable event_snapshot : std_ulogic_vector(7 downto 0);
    variable event_open : boolean := false;
    variable retained_snapshot : std_ulogic_vector(7 downto 0);
    variable retained_identity : std_ulogic_vector(47 downto 0);
    variable retained_open : boolean := false;
  begin
    if rising_edge(can_clk) and valid='1' then
      assert unsigned(report_data(78 downto 68)) = 16#1FA# and report_data(67 downto 64) = "1000"
        severity failure;
      case report_data(63 downto 56) is
        when x"2F" =>
          assert report_data(55 downto 0)=x"01010006000000" and not event_open and not retained_open severity failure;
        when x"28" =>
          assert received_events < EXPECTED'length and not event_open severity failure;
          assert report_data(7 downto 0)=EXPECTED(received_events) and
            report_data(15 downto 8)=EVENT_SEQUENCES(received_events)
            report "Unexpected diagnostic cause or order at event " & integer'image(received_events) severity failure;
          event_snapshot := report_data(55 downto 48);
          event_open := true;
        when x"29" =>
          assert event_open and report_data(55 downto 48)=event_snapshot severity failure;
          case received_events is
            when 2 => assert report_data(47 downto 24)=x"E00D87" severity failure;
            when 3 => assert report_data(47 downto 46)="00" and report_data(23 downto 0)=x"80BB00"
              report "Incorrect timeout context" severity failure;
            when 4 => assert report_data(47 downto 40)=x"01" and report_data(2)='0' severity failure;
            when 5 => assert report_data(47 downto 40)=x"01" and report_data(2)='1' severity failure;
            when others => null;
          end case;
          received_events <= received_events+1;
          event_open := false;
        when x"30" =>
          assert not retained_open and report_data(15 downto 0)=x"0102" severity failure;
          if retained_count=0 then retained_identity:=report_data(47 downto 0);
          else assert retained_identity=report_data(47 downto 0) severity failure; end if;
          retained_snapshot:=report_data(55 downto 48);
          retained_open:=true;
        when x"31" =>
          assert retained_open and report_data(55 downto 48)=retained_snapshot and
            report_data(47 downto 40)=x"48" severity failure;
          retained_count<=retained_count+1;
          retained_open:=false;
        when x"2A" =>
          assert report_data(47 downto 0)=x"050000001200" severity failure;
          seen_source5 <= true;
        when x"2C" =>
          assert report_data(47 downto 0)=x"010001000100" severity failure;
        when x"2D" =>
          assert report_data(47 downto 0)=x"010001000000" severity failure;
          seen_can_counts <= true;
        when x"2E" =>
          assert report_data(7 downto 0)=x"02" severity failure;
          if report_data(15 downto 8)=x"01" then
            assert report_data(47 downto 16)=x"00000000" severity failure;
            seen_health <= true;
          elsif report_data(15 downto 8)=x"02" then
            assert report_data(47 downto 16)=x"05000500" severity failure;
            seen_totals <= true;
          elsif report_data(15 downto 8)=x"07" then
            assert report_data(47 downto 16)=x"01000000" severity failure;
            seen_raw_crc <= true;
          end if;
        when others => null;
      end case;
    end if;
  end process;

  process
  begin
    wait for 67 ms;
    assert received_events=EXPECTED'length and retained_count>=2 and seen_source5 and seen_can_counts and
      seen_health and seen_raw_crc and seen_totals
      report "Missing diagnostic observations" severity failure;
    report "TEST_SUMMARY diagnostic_observers failures=0";
    std.env.finish;
  end process;
end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity diagnostic_retention_tb is end entity;

architecture test of diagnostic_retention_tb is
  signal clk : std_ulogic := '0';
  signal rst : std_ulogic := '1';
  signal flags : std_ulogic_vector(7 downto 0) := x"00";
  signal context_value : std_ulogic_vector(47 downto 0) := (others => '0');
  signal valid : std_ulogic;
  signal data : std_ulogic_vector(78 downto 0);
  signal repetitions : natural := 0;
  signal overflow_seen, totals_seen, recovery_seen : boolean := false;
begin
  clk <= not clk after 6.25 ns;
  reports : entity work.flexray_log_can_diagnostics
    generic map (ENABLED=>true, EXTENDED_DIAGNOSTICS=>true, OBSERVATION_INPUTS=>true,
      EVENT_QUEUE_DEPTH=>2, PERIOD_CYCLES=>256, CLOCKS_PER_EVENT_TICK=>4)
    port map (src_clk=>clk,dst_clk=>clk,rst=>rst,stats=>(others=>'0'),
      event_flags=>flags,event_context=>context_value,m_valid=>valid,m_ready=>'1',
      m_data=>data,dropped_full=>open,dropped_stale=>open);

  process
    procedure event(bitmap : std_ulogic_vector(7 downto 0); detail : std_ulogic_vector(47 downto 0)) is
    begin
      wait until falling_edge(clk); flags<=bitmap; context_value<=detail;
    end procedure;
  begin
    wait for 100 ns;
    rst<='0';
    event(x"80",x"111111111111");
    event(x"40",x"222222222222");
    event(x"02",x"FEDCBA987654"); -- First loss arrives with both queue slots occupied.
    event(x"20",x"000000000000");
    for i in 1 to 32 loop
      event(x"01",x"123456789ABC");
      event(x"20",x"000000000000");
    end loop;
    event(x"00",x"000000000000");
    wait for 140 us;
    assert overflow_seen and totals_seen and recovery_seen and repetitions>=3
      report "First-loss record or pre-queue totals were not preserved through overflow" severity failure;
    report "TEST_SUMMARY diagnostic_retention failures=0";
    std.env.finish;
  end process;

  process(clk)
    variable retained : std_ulogic_vector(47 downto 0);
    variable snapshot : std_ulogic_vector(7 downto 0);
    variable waiting_context : boolean := false;
  begin
    if rising_edge(clk) and valid='1' then
      case data(63 downto 56) is
        when x"30" =>
          assert not waiting_context and data(15 downto 0)=x"0202" severity failure;
          if repetitions=0 then retained:=data(47 downto 0);
          else assert retained=data(47 downto 0) severity failure; end if;
          snapshot:=data(55 downto 48);
          waiting_context:=true;
        when x"31" =>
          assert waiting_context and snapshot=data(55 downto 48) and data(47 downto 0)=x"547698BADCFE"
            severity failure;
          waiting_context:=false;
          repetitions<=repetitions+1;
        when x"2E" =>
          case data(15 downto 8) is
            when x"01" =>
              if data(47 downto 16)/=x"00000000" then overflow_seen<=true; end if;
            when x"02" =>
              assert data(47 downto 16)=x"21002100" severity failure;
              totals_seen<=true;
            when x"05" =>
              assert data(47 downto 16)=x"00000300" severity failure;
              recovery_seen<=true;
            when others => null;
          end case;
        when others => null;
      end case;
    end if;
  end process;
end architecture;
