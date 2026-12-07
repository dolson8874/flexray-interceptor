library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Eight version-2 CAN pages carry a coherent 48-byte statistics snapshot.
-- Every page carries six bytes of the snapshot. No SPI format change.
-- An independent 0x2F record carries firmware identity (no snapshot sequence).
-- Reuse the bounded/expiring async CAN collector with a locally generated
-- eight-byte record (not a received FlexRay frame or an on-wire FlexRay ID).
entity flexray_log_can_diagnostics is
  generic (
    ENABLED : boolean := false;
    CAN_ID : natural range 0 to 2047 := 16#1FA#;
    PERIOD_CYCLES : positive := 80000000;
    MAX_AGE_CYCLES : positive := 80000000;
    EXTENDED_DIAGNOSTICS : boolean := false;
    CLOCKS_PER_EVENT_TICK : positive := 8000; -- 100 us at 80 MHz
    EVENT_QUEUE_DEPTH : positive := 8;
    HEALTH_INTERVAL : positive range 2 to integer'high := 4
  );
  port (
    src_clk, dst_clk, rst : in std_ulogic;
    stats : in std_ulogic_vector(383 downto 0);
    m_valid : out std_ulogic;
    m_ready : in std_ulogic;
    m_data : out std_ulogic_vector(78 downto 0);
    dropped_full, dropped_stale : out std_ulogic_vector(31 downto 0);
    -- Inputs are sampled in src_clk. Each nonzero bitmap is one record.
    event_flags : in std_ulogic_vector(7 downto 0) := (others => '0');
    event_context : in std_ulogic_vector(47 downto 0) := (others => '0');
    health_pages : in std_ulogic_vector(191 downto 0) := (others => '0')
  );
end entity;

architecture rtl of flexray_log_can_diagnostics is
  -- Release identity: update for every distributed bitstream/source release.
  -- BUILD_ID is an explicitly assigned release number, not a Git hash.
  constant FW_MAJOR : natural range 0 to 255 := 1;
  constant FW_MINOR : natural range 0 to 255 := 1;
  constant FW_PATCH : natural range 0 to 255 := 0;
  constant BUILD_ID : std_ulogic_vector(31 downto 0) := x"00000003";
  signal snapshot : std_ulogic_vector(383 downto 0) := (others => '0');
  signal sequence_number : unsigned(7 downto 0) := (others => '1');
  signal timer : natural range 0 to PERIOD_CYCLES-1 := 0;
  signal page : natural range 0 to 10 := 0;
  type page_pair is array (0 to 1) of std_ulogic_vector(47 downto 0);
  signal extra_payload : page_pair;
  signal extra_event : boolean := false;
  signal health_bank, sampled_bank : natural range 0 to 2 := 0;
  type event_queue is array (0 to EVENT_QUEUE_DEPTH-1) of page_pair;
  signal event_records : event_queue;
  signal head, tail : natural range 0 to EVENT_QUEUE_DEPTH-1 := 0;
  signal queued : natural range 0 to EVENT_QUEUE_DEPTH := 0;
  signal ticks, missed, periods : unsigned(31 downto 0);
  signal event_seq : unsigned(7 downto 0);
  signal tick_divider : natural range 0 to CLOCKS_PER_EVENT_TICK-1 := 0;
  signal health_timer : natural range 0 to HEALTH_INTERVAL-1 := 0;
  signal active, frame_valid : std_ulogic := '0';
  signal frame : work.flexray.message;
begin
  assert PERIOD_CYCLES >= 32 report "Diagnostic period too short for eight pages" severity failure;
  frame.flags <= (others => '0'); frame.frame_id <= (others => '0');
  frame.payload_length <= "0000100"; frame.header_crc <= (others => '0');
  frame.cycle_count <= (others => '0'); frame.crc <= (others => '0');
  process(src_clk, rst)
    variable value : std_ulogic_vector(47 downto 0);
    variable dequeue, enqueue : boolean;
  begin
    if rst = '1' then
      timer <= 0; page <= 0; active <= '0'; frame_valid <= '0';
      snapshot <= (others => '0'); sequence_number <= (others => '1');
      frame.data <= (others => (others => '0'));
      head <= 0; tail <= 0; queued <= 0;
      ticks <= (others => '0'); tick_divider <= 0; periods <= (others => '0');
      health_timer <= 0;
      missed <= (others => '0'); event_seq <= (others => '0');
      health_bank <= 0; sampled_bank <= 0; extra_event <= false;
    elsif rising_edge(src_clk) then
      frame_valid <= '0';
      if ENABLED then
        dequeue := false;
        enqueue := false;
        if EXTENDED_DIAGNOSTICS then
          if tick_divider = CLOCKS_PER_EVENT_TICK-1 then
            ticks <= ticks+1; tick_divider <= 0;
          else tick_divider <= tick_divider+1; end if;
        end if;
        if timer = PERIOD_CYCLES-1 then
          timer <= 0; snapshot <= stats; sequence_number <= sequence_number+1;
          active <= '1'; page <= 0;
          if EXTENDED_DIAGNOSTICS then
            periods <= periods+1;
            if health_timer = HEALTH_INTERVAL-1 then health_timer <= 0;
            else health_timer <= health_timer+1; end if;
            dequeue := queued /= 0 and health_timer /= HEALTH_INTERVAL-1;
            extra_event <= dequeue;
            if dequeue then
              extra_payload <= event_records(head);
              head <= (head+1) mod EVENT_QUEUE_DEPTH;
            elsif health_timer = HEALTH_INTERVAL-1 or health_bank = 2 then
              -- Byte 7 marks the 100 us event schema. Keep a health report
              -- available even with a continuously full event queue.
              sampled_bank <= 2;
              extra_payload(0) <= x"0100" & std_ulogic_vector(periods+1);
              extra_payload(1) <= x"0101" & std_ulogic_vector(missed);
              if health_timer /= HEALTH_INTERVAL-1 then health_bank <= 0; end if;
            else
              sampled_bank <= health_bank;
              extra_payload(0) <= health_pages(health_bank*96+47 downto health_bank*96);
              extra_payload(1) <= health_pages(health_bank*96+95 downto health_bank*96+48);
              health_bank <= health_bank+1;
            end if;
          end if;
        else timer <= timer+1; end if;
        if EXTENDED_DIAGNOSTICS and event_flags /= x"00" then
          event_seq <= event_seq+1;
          if queued < EVENT_QUEUE_DEPTH or dequeue then
            event_records(tail)(0) <= event_flags & std_ulogic_vector(event_seq) & std_ulogic_vector(ticks);
            event_records(tail)(1) <= event_context;
            tail <= (tail+1) mod EVENT_QUEUE_DEPTH;
            enqueue := true;
          elsif missed /= x"FFFFFFFF" then
            missed <= missed+1;
          end if;
        end if;
        if enqueue and not dequeue then queued <= queued+1;
        elsif dequeue and not enqueue then queued <= queued-1; end if;
        if active = '1' and frame_valid = '0' then
          if page = 8 then
            frame.data(0) <= x"2F";
            frame.data(1) <= std_logic_vector(to_unsigned(FW_MAJOR, 8));
            frame.data(2) <= std_logic_vector(to_unsigned(FW_MINOR, 8));
            frame.data(3) <= std_logic_vector(to_unsigned(FW_PATCH, 8));
            for byte_index in 0 to 3 loop
              frame.data(4+byte_index) <= std_logic_vector(BUILD_ID(byte_index*8+7 downto byte_index*8));
            end loop;
          elsif page >= 9 then
            if extra_event then
              frame.data(0) <= std_logic_vector(to_unsigned(16#28#+page-9, 8));
            elsif sampled_bank = 2 then
              frame.data(0) <= x"2E";
            else
              frame.data(0) <= std_logic_vector(to_unsigned(16#2A#+2*sampled_bank+page-9, 8));
            end if;
            frame.data(1) <= std_logic_vector(sequence_number);
            value := extra_payload(page-9);
            for byte_index in 0 to 5 loop
              frame.data(2+byte_index) <= value(byte_index*8+7 downto byte_index*8);
            end loop;
          else
            value := snapshot(page*48+47 downto page*48);
            frame.data(0) <= std_logic_vector(to_unsigned(16#20#+page, 8));
            frame.data(1) <= std_logic_vector(sequence_number);
            for byte_index in 0 to 5 loop
              frame.data(2+byte_index) <= std_logic_vector(value(byte_index*8+7 downto byte_index*8));
            end loop;
          end if;
          frame_valid <= '1';
          if page = 10 or (page = 8 and not EXTENDED_DIAGNOSTICS) then
            active <= '0';
          else page <= page+1; end if;
        end if;
      end if;
    end if;
  end process;
  collector : entity work.flexray_can_queue generic map (
    ENABLED => ENABLED, FRAME_ID => 0, CAN_ID => CAN_ID, BYTE_COUNT => 8,
    MIN_CAPTURE_CYCLES => 0, MAX_AGE_CYCLES => MAX_AGE_CYCLES)
  port map (
    src_clk => src_clk, dst_clk => dst_clk, rst => rst,
    frame_valid => frame_valid, frame => frame,
    m_valid => m_valid, m_ready => m_ready, m_data => m_data,
    dropped_full => dropped_full, dropped_stale => dropped_stale);
end architecture;
