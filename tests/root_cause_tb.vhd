library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.flexray_reference.all;
use std.textio.all;

entity root_cause_tb is end entity;
architecture test of root_cause_tb is
  signal clk : std_ulogic := '0';
  signal rst : std_ulogic := '1';
  signal wire_rx : std_ulogic := '1';
  signal sampled_rx, glitch : std_ulogic := '0';
  signal inject_glitch : boolean := false;
  signal link : std_ulogic_vector(8 downto 0) := "100001111";
  signal flags, base_flags : std_ulogic_vector(7 downto 0);
  signal context_value, base_context : std_ulogic_vector(47 downto 0);
  signal tx, override, base_tx, base_override, sync, base_sync : std_ulogic;
  signal valid : std_ulogic;
  signal data : std_ulogic_vector(78 downto 0);
  signal scenario : natural := 0;
  signal root_complete, transport_complete : boolean := false;
  signal reset_count : natural := 0;
  type words_t is array (0 to 63) of std_ulogic_vector(31 downto 0);
  signal words : words_t := (others => (others => '0'));
  signal last_flags : std_ulogic_vector(7 downto 0) := x"00";
  function crc32(values : words_t) return std_ulogic_vector is
    variable c : unsigned(31 downto 0) := x"FFFFFFFF";
  begin
    for word_index in 0 to 62 loop
      for bit_index in 0 to 31 loop
        if (c(0) xor values(word_index)(bit_index)) = '1' then c := shift_right(c,1) xor x"EDB88320";
        else c := shift_right(c,1); end if;
      end loop;
    end loop;
    return std_ulogic_vector(not c);
  end function;
begin
  clk <= not clk after 6.25 ns;
  sampled_rx <= wire_rx xor glitch;
  process
  begin
    loop
      wait until inject_glitch;
      wait for 8 us;
      wait until wire_rx='1'; wait for 37.5 ns;
      glitch<='1';wait for 12.5 ns;glitch<='0';
      wait until not inject_glitch;
    end loop;
  end process;
  dut : entity work.flexray_torque_intercept
    generic map (SYNC_TIMEOUT_CYCLES=>16000)
    port map (clk=>clk,rst=>rst,rx=>sampled_rx,torque=>(others=>'0'),sign=>(others=>'0'),enable=>'0',
      tx=>tx,override=>override,sync_debug=>sync,diag_event_flags=>flags,diag_event_context=>context_value,diag_link=>link);
  reference : entity work.root_baseline_intercept
    generic map (SYNC_TIMEOUT_CYCLES=>16000)
    port map (clk=>clk,rst=>rst,rx=>sampled_rx,torque=>(others=>'0'),sign=>(others=>'0'),enable=>'0',
      tx=>base_tx,override=>base_override,sync_debug=>base_sync,diag_event_flags=>base_flags,diag_event_context=>base_context);
  reports : entity work.flexray_log_can_diagnostics
    generic map (ENABLED=>true,EXTENDED_DIAGNOSTICS=>true,OBSERVATION_INPUTS=>true,
      PERIOD_CYCLES=>2048,MAX_AGE_CYCLES=>16000)
    port map (src_clk=>clk,dst_clk=>clk,rst=>rst,stats=>(others=>'0'),
      event_flags=>flags,event_context=>context_value,m_valid=>valid,m_ready=>'1',m_data=>data,
      dropped_full=>open,dropped_stale=>open);
  -- Exercise actual opposite-direction TX taps without driving the receiver.
  process(clk)
    variable cycles : natural := 0;
  begin
    if rising_edge(clk) then
      if rst='1' then cycles:=0; link<="100001111";
      else
        cycles:=cycles+1;
        if cycles mod 8=0 then link(3)<=not link(3); end if;
        link(5)<='1'; link(7)<=not link(7);
      end if;
    end if;
  end process;
  process(clk)
    variable seen : std_ulogic_vector(63 downto 0) := (others=>'0');
    variable index : natural;
    variable v : words_t;
  begin
    if rising_edge(clk) then
      if rst='1' then seen:=(others=>'0'); root_complete<=false; last_flags<=x"00";
      else
        assert tx=base_tx and override=base_override and sync=base_sync and flags=base_flags
          report "Observation changed receiver or forwarding decisions" severity failure;
        if flags/=x"00" then
          assert context_value=base_context report "Event context changed" severity failure;
          if flags(4 downto 0)/="00000" then last_flags<=flags; end if;
        elsif context_value(47 downto 40)=x"A6" then
          index:=to_integer(unsigned(context_value(39 downto 32)));
          assert index<64 severity failure;
          if root_complete then
            assert words(index)=context_value(31 downto 0) report "Frozen root record overwritten" severity failure;
          else
            v:=words; v(index):=context_value(31 downto 0); words(index)<=v(index); seen(index):='1';
            if seen=(seen'range=>'1') then
              assert v(0)=x"36524301" and crc32(v)=v(63) report "Root schema/CRC failure" severity failure;
              root_complete<=true;
            end if;
          end if;
        end if;
      end if;
    end if;
  end process;
  process(clk)
    file output : text open write_mode is "root_diagnostics.csv";
    variable row : line;
    variable header : boolean := false;
    variable mask : std_ulogic_vector(63 downto 0) := (others=>'0');
    variable index : natural;
    variable received : words_t;
    variable frame_count : natural := 0;
    variable sequence_value : std_ulogic_vector(7 downto 0);
  begin
    if rising_edge(clk) then
      if not header then write(row,string'("time_s,source,length,data_hex")); writeline(output,row); header:=true; end if;
      if rst='1' then mask:=(others=>'0');transport_complete<=false;frame_count:=0;
      elsif valid='1' then
        assert data(78 downto 68)=std_ulogic_vector(to_unsigned(16#1FA#,11)) severity failure;
        if data(63 downto 56)=x"20" then
          frame_count:=1; sequence_value:=data(55 downto 48);
        else frame_count:=frame_count+1; end if;
        assert frame_count<=11 report "CAN frame budget exceeded" severity failure;
        write(row,real'image(real(now / 1 ns)/1.0e9));write(row,string'(",0,8,"));
        write(row,to_hstring(data(63 downto 0)));writeline(output,row);
        if data(63 downto 56)=x"32" then
          assert data(7 downto 0)=x"A6" severity failure;
          index:=to_integer(unsigned(data(15 downto 8)));
          for i in 0 to 3 loop received(index)(8*i+7 downto 8*i):=data(47-8*i downto 40-8*i); end loop;
          assert received(index)=words(index) report "CAN root word mismatch" severity failure;
          mask(index):='1';
          if mask=(mask'range=>'1') then
            assert crc32(received)=received(63) severity failure; transport_complete<=true;
          end if;
        end if;
      end if;
    end if;
  end process;
  process
    variable expected : std_ulogic_vector(7 downto 0);
    procedure byte_out(value : std_ulogic_vector(7 downto 0)) is
    begin
      wire_rx<='1';wait for 100 ns;wire_rx<='0';wait for 100 ns;
      for i in 7 downto 0 loop wire_rx<=value(i);wait for 100 ns;end loop;
    end procedure;
  begin
    for test in 0 to 9 loop
      scenario<=test; rst<='1';wire_rx<='1';wait for 3 us;rst<='0';wait for 5 us;
      send_frame(wire_rx,31,0);wait for 5 us;
      case test is
        when 0 => send_frame(wire_rx,31,4,bad_header_crc=>true);expected:=x"01";
        when 1 => inject_glitch<=true;send_frame(wire_rx,31,4,bad_crc=>true);inject_glitch<=false;expected:=x"02";
        when 2 => send_frame(wire_rx,31,4,payload_words=>12);expected:=x"04";
        when 3 => send_frame(wire_rx,31,4,neutral=>false,message_counter=>7);expected:=x"08";
        when 4 => expected:=x"10";
        when 5 =>
          wire_rx<='0';wait for 900 ns;wire_rx<='1';wait for 100 ns;
          byte_out(x"00");byte_out(x"1F");wire_rx<='1';expected:=x"10";
        when 6 => send_frame(wire_rx,31,4,reference_marker=>x"61");expected:=x"10";
        when 7 => send_frame(wire_rx,30,4);expected:=x"10";
        when 8 => send_frame(wire_rx,31,1);expected:=x"10";
        when 9 => send_frame(wire_rx,31,4,bad_crc=>true,bad_header_crc=>true);expected:=x"03";
        when others => null;
      end case;
      wait for 300 us;
      assert root_complete and last_flags=expected report "Missing/wrong first loss, case "&integer'image(test) severity failure;
      assert words(7)(20 downto 16)=expected(4 downto 0) severity failure;
      assert unsigned(words(3))/=0 and words(62)(9)='1' and words(62)(11 downto 10)="11" severity failure;
      case test is
        when 0 => assert words(11)(10 downto 0)/="00000000000" and words(11)(11)='0' severity failure;
        when 1 =>
          assert words(10)(23 downto 0)/=x"000000" and words(11)(11)='1' severity failure;
          assert unsigned(words(22)(15 downto 0))>0 and unsigned(words(23)(15 downto 0))>0
            report "Glitch sample/pulse diagnostics missing" severity failure;
          assert unsigned(words(21)(15 downto 0))>0 and unsigned(words(21)(31 downto 16))>0
            report "Opposite TX/guard correlation missing" severity failure;
        when 2 => assert words(13)(27 downto 24)=x"3" severity failure;
        when 3 => assert words(13)(27 downto 24)=x"4" severity failure;
        when 4 => assert words(13)=x"00000000" and words(62)(31 downto 24)=x"00" severity failure;
        when 5 => assert words(13)(27 downto 24)=x"7" and unsigned(words(18)(15 downto 0))/=0 and words(11)(13)='1' severity failure;
        when 6 => assert words(13)(27 downto 24)=x"9" and words(62)(30)='1' and words(28)(16 downto 9)=x"61" severity failure;
        when 7 => assert words(62)(25)='1' and words(62)(27 downto 26)="00" severity failure;
        when 8 => assert words(13)(27 downto 24)=x"8" and words(62)(29)='1' severity failure;
        when 9 => assert words(10)(23 downto 0)/=x"000000" and words(11)(10 downto 0)/="00000000000" severity failure;
        when others => null;
      end case;
      -- A later loss/recovery must not overwrite the first evidence.
      send_frame(wire_rx,31,8);wait for 5 us;send_frame(wire_rx,31,12,bad_crc=>true);
      wait for 4 ms;
      assert transport_complete report "Root record not exported within reserved slots" severity failure;
      report "ROOT_CASE_PASS "&integer'image(test);
    end loop;
    report "TEST_SUMMARY root_cause failures=0 cases=10";std.env.finish;
  end process;
end architecture;
