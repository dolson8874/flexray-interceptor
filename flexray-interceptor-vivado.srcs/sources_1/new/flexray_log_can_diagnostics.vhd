library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
library xpm;
use xpm.vcomponents.all;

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
    OBSERVATION_INPUTS : boolean := false;
    CLOCKS_PER_EVENT_TICK : positive := 8000; -- 100 us at 80 MHz
    EVENT_QUEUE_DEPTH : positive := 8;
    HEALTH_INTERVAL : positive := 4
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
    health_pages : in std_ulogic_vector(191 downto 0) := (others => '0');
    can_event : in std_ulogic_vector(55 downto 0) := (others => '0');
    can_rx_counts : in std_ulogic_vector(79 downto 0) := (others => '0');
    original_stats : in std_ulogic_vector(47 downto 0) := (others => '0')
  );
end entity;

architecture rtl of flexray_log_can_diagnostics is
  -- Release identity: update for every distributed bitstream/source release.
  -- BUILD_ID is an explicitly assigned release number, not a Git hash.
  constant FW_MAJOR : natural range 0 to 255 := 1;
  constant FW_MINOR : natural range 0 to 255 := 1;
  constant FW_PATCH : natural range 0 to 255 := 0;
  constant BUILD_ID : std_ulogic_vector(31 downto 0) := x"00000006";
  constant BASE_BUILD_ID : std_ulogic_vector(31 downto 0) := x"00000003";
  signal snapshot : std_ulogic_vector(383 downto 0) := (others => '0');
  signal sequence_number : unsigned(7 downto 0) := (others => '1');
  signal timer : natural range 0 to PERIOD_CYCLES-1 := 0;
  signal page : natural range 0 to 10 := 0;
  type page_pair is array (0 to 1) of std_ulogic_vector(47 downto 0);
  signal extra_payload : page_pair;
  signal extra_event, extra_first : boolean := false;
  signal first_loss : page_pair;
  signal first_valid, recovered : boolean := false;
  signal first_recovery_tick : unsigned(31 downto 0);
  signal first_repeat : natural range 0 to 7 := 0;
  type count16_array is array (0 to 6) of unsigned(15 downto 0);
  signal sync_counts : count16_array;
  type count32_array is array (0 to 4) of std_ulogic_vector(31 downto 0);
  signal rx_counts : count32_array;
  signal health_slot : natural range 0 to 7 := 0;
  type root_words_t is array (0 to 63) of std_ulogic_vector(31 downto 0);
  signal root_words : root_words_t := (others => (others => '0'));
  signal root_seen : std_ulogic_vector(63 downto 0) := (others => '0');
  signal extra_root : boolean := false;
  signal root_cursor : natural range 0 to 31 := 0;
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
  signal observed_event : std_ulogic_vector(55 downto 0);
  signal observed_health : std_ulogic_vector(191 downto 0);
  signal tx_full, tx_stale : std_ulogic_vector(31 downto 0);

  function metric(kind : natural; value : std_ulogic_vector(31 downto 0)) return std_ulogic_vector is
  begin
    return x"02" & std_ulogic_vector(to_unsigned(kind, 8)) & value;
  end function;

  function packed_counts(high_count, low_count : unsigned(15 downto 0)) return std_ulogic_vector is
  begin
    return std_ulogic_vector(high_count) & std_ulogic_vector(low_count);
  end function;

  function saturate_16(value : std_ulogic_vector(31 downto 0)) return std_ulogic_vector is
  begin
    if value(31 downto 16) /= x"0000" then return x"FFFF"; end if;
    return value(15 downto 0);
  end function;
begin
  assert PERIOD_CYCLES >= 32 report "Diagnostic period too short for eight pages" severity failure;
  assert not EXTENDED_DIAGNOSTICS or HEALTH_INTERVAL >= 2
    report "At least one diagnostic period must be available for event reports" severity failure;
  frame.flags <= (others => '0'); frame.frame_id <= (others => '0');
  frame.payload_length <= "0000100"; frame.header_crc <= (others => '0');
  frame.cycle_count <= (others => '0'); frame.crc <= (others => '0');
  dropped_full <= tx_full;
  dropped_stale <= tx_stale;

  live : if ENABLED and EXTENDED_DIAGNOSTICS and OBSERVATION_INPUTS generate
    signal source_reset, dest_reset, full, empty, wr_busy, rd_busy : std_logic;
    signal write_event, read_event : std_logic;
    signal crossed_event : std_logic_vector(55 downto 0);
    signal event_losses : unsigned(15 downto 0);
    signal crossed_losses : std_logic_vector(15 downto 0);
    signal crossed_stale : std_logic_vector(31 downto 0);
    signal crossed_rx : std_logic_vector(79 downto 0);
  begin
    can_reset : xpm_cdc_async_rst generic map (DEST_SYNC_FF=>4, RST_ACTIVE_HIGH=>1)
      port map (src_arst=>rst, dest_clk=>dst_clk, dest_arst=>source_reset);
    event_reset : xpm_cdc_async_rst generic map (DEST_SYNC_FF=>4, RST_ACTIVE_HIGH=>1)
      port map (src_arst=>rst, dest_clk=>src_clk, dest_arst=>dest_reset);
    write_event <= '1' when can_event(55 downto 48) /= x"00" and
      source_reset = '0' and full = '0' and wr_busy = '0' else '0';
    read_event <= '1' when event_flags = x"00" and
      dest_reset = '0' and empty = '0' and rd_busy = '0' else '0';
    observed_event <= std_ulogic_vector(crossed_event) when read_event = '1' else
      event_flags & event_context;
    event_crossing : xpm_fifo_async
      generic map (
        FIFO_MEMORY_TYPE=>"distributed", FIFO_WRITE_DEPTH=>16,
        WRITE_DATA_WIDTH=>56, READ_DATA_WIDTH=>56, READ_MODE=>"fwft",
        FIFO_READ_LATENCY=>0, CDC_SYNC_STAGES=>3, USE_ADV_FEATURES=>"0000", SIM_ASSERT_CHK=>1)
      port map (
        sleep=>'0', rst=>source_reset, wr_clk=>dst_clk, wr_en=>write_event,
        din=>std_logic_vector(can_event), full=>full, wr_rst_busy=>wr_busy,
        rd_clk=>src_clk, rd_en=>read_event, dout=>crossed_event, empty=>empty,
        rd_rst_busy=>rd_busy, overflow=>open, underflow=>open, prog_full=>open,
        prog_empty=>open, wr_data_count=>open, rd_data_count=>open, wr_ack=>open,
        data_valid=>open, injectsbiterr=>'0', injectdbiterr=>'0', sbiterr=>open, dbiterr=>open);
    process(dst_clk)
    begin
      if rising_edge(dst_clk) then
        if source_reset = '1' then event_losses <= (others => '0');
        elsif can_event(55 downto 48) /= x"00" and write_event = '0' and event_losses /= x"FFFF" then
          event_losses <= event_losses+1;
        end if;
      end if;
    end process;
    losses_crossing : xpm_cdc_gray
      generic map (DEST_SYNC_FF=>3, INIT_SYNC_FF=>1, REG_OUTPUT=>1, WIDTH=>16)
      port map (src_clk=>dst_clk, src_in_bin=>std_logic_vector(event_losses),
        dest_clk=>src_clk, dest_out_bin=>crossed_losses);
    stale_crossing : xpm_cdc_gray
      generic map (DEST_SYNC_FF=>3, INIT_SYNC_FF=>1, REG_OUTPUT=>1, WIDTH=>32)
      port map (src_clk=>dst_clk, src_in_bin=>std_logic_vector(tx_stale),
        dest_clk=>src_clk, dest_out_bin=>crossed_stale);
    counts_crossing : for i in 0 to 4 generate
      count_crossing : xpm_cdc_gray
        generic map (DEST_SYNC_FF=>3, INIT_SYNC_FF=>1, REG_OUTPUT=>1, WIDTH=>16)
        port map (src_clk=>dst_clk, src_in_bin=>std_logic_vector(can_rx_counts(i*16+15 downto i*16)),
          dest_clk=>src_clk, dest_out_bin=>crossed_rx(i*16+15 downto i*16));
    end generate;
    observed_health <= x"0000" & std_ulogic_vector(crossed_rx) &
      saturate_16(std_ulogic_vector(crossed_stale)) & saturate_16(tx_full) &
      std_ulogic_vector(crossed_losses) & original_stats;
  end generate;

  fixture : if not (ENABLED and EXTENDED_DIAGNOSTICS and OBSERVATION_INPUTS) generate
    observed_event <= event_flags & event_context;
    observed_health <= health_pages;
  end generate;
  process(src_clk, rst)
    variable value : std_ulogic_vector(47 downto 0);
    variable dequeue, enqueue, report_first, retain_first, report_input : boolean;
    variable recovery_flags : std_ulogic_vector(15 downto 0);
    variable rx_bank : natural range 0 to 255;
  begin
    if rst = '1' then
      timer <= 0; page <= 0; active <= '0'; frame_valid <= '0';
      snapshot <= (others => '0'); sequence_number <= (others => '1');
      frame.data <= (others => (others => '0'));
      head <= 0; tail <= 0; queued <= 0;
      ticks <= (others => '0'); tick_divider <= 0; periods <= (others => '0');
      health_timer <= 0;
      missed <= (others => '0'); event_seq <= (others => '0');
      health_bank <= 0; sampled_bank <= 0; extra_event <= false; extra_first <= false;
      first_loss <= (others => (others => '0'));
      first_valid <= false; recovered <= false;
      first_recovery_tick <= (others => '0');
      first_repeat <= 0; health_slot <= 0;
      root_words <= (others => (others => '0')); root_seen <= (others => '0');
      extra_root <= false; root_cursor <= 0;
      sync_counts <= (others => (others => '0'));
      rx_counts <= (others => (others => '0'));
    elsif rising_edge(src_clk) then
      frame_valid <= '0';
      if ENABLED then
        dequeue := false;
        enqueue := false;
        retain_first := EXTENDED_DIAGNOSTICS and OBSERVATION_INPUTS and
          not first_valid and event_flags(4 downto 0) /= "00000";
        report_input := observed_event(55 downto 48) /= x"00";
        if EXTENDED_DIAGNOSTICS and OBSERVATION_INPUTS then
          if event_flags(4 downto 0) /= "00000" then
            for i in 0 to 4 loop
              if event_flags(i) = '1' and sync_counts(i) /= x"FFFF" then
                sync_counts(i) <= sync_counts(i)+1;
              end if;
            end loop;
            if sync_counts(5) /= x"FFFF" then sync_counts(5) <= sync_counts(5)+1; end if;
          end if;
          if event_flags(5) = '1' then
            if sync_counts(6) /= x"FFFF" then sync_counts(6) <= sync_counts(6)+1; end if;
            if first_valid and not recovered then
              recovered <= true;
              first_recovery_tick <= ticks;
            end if;
          end if;
          if event_flags = x"00" then
            rx_bank := to_integer(unsigned(event_context(39 downto 32)));
            if event_context(47 downto 40) = x"00" and rx_bank <= 4 then
              rx_counts(rx_bank) <= event_context(31 downto 0);
            elsif event_context(47 downto 40) = x"A6" and rx_bank <= 63 then
              root_words(rx_bank) <= event_context(31 downto 0);
              root_seen(rx_bank) <= '1';
            end if;
          end if;
          -- First loss has a dedicated record. Acquire events are counted before the queue.
          report_input := report_input and not retain_first and event_flags(5) = '0';
        end if;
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
            report_first := OBSERVATION_INPUTS and first_valid and first_repeat = 0 and
              health_timer /= HEALTH_INTERVAL-1 and not
              (health_timer = 1 and root_seen = (root_seen'range => '1'));
            if report_first then first_repeat <= 7;
            elsif first_repeat /= 0 then first_repeat <= first_repeat-1; end if;
            dequeue := queued /= 0 and health_timer /= HEALTH_INTERVAL-1 and not report_first and
              not (OBSERVATION_INPUTS and health_timer = 1 and root_seen = (root_seen'range => '1'));
            extra_root <= false;
            extra_event <= dequeue;
            extra_first <= report_first;
            if report_first then
              extra_payload <= first_loss;
            elsif OBSERVATION_INPUTS and health_timer = 1 and root_seen = (root_seen'range => '1') then
              extra_root <= true;
              extra_payload(0) <= x"A6" & std_ulogic_vector(to_unsigned(root_cursor*2,8)) & root_words(root_cursor*2);
              extra_payload(1) <= x"A6" & std_ulogic_vector(to_unsigned(root_cursor*2+1,8)) & root_words(root_cursor*2+1);
              root_cursor <= (root_cursor+1) mod 32;
            elsif OBSERVATION_INPUTS and health_timer = HEALTH_INTERVAL-1 then
              sampled_bank <= 2;
              case health_slot is
                when 0 =>
                  extra_payload(0) <= metric(0, std_ulogic_vector(periods+1));
                  extra_payload(1) <= metric(1, std_ulogic_vector(missed));
                when 1 =>
                  extra_payload(0) <= metric(2, packed_counts(sync_counts(6), sync_counts(5)));
                  extra_payload(1) <= metric(3, packed_counts(sync_counts(1), sync_counts(0)));
                when 2 =>
                  extra_payload(0) <= metric(4, packed_counts(sync_counts(3), sync_counts(2)));
                  recovery_flags := (others => '0');
                  if recovered then recovery_flags(0) := '1'; end if;
                  if first_valid then recovery_flags(1) := '1'; end if;
                  extra_payload(1) <= metric(5, recovery_flags & std_ulogic_vector(sync_counts(4)));
                when 3 =>
                  extra_payload(0) <= metric(6, std_ulogic_vector(first_recovery_tick));
                  extra_payload(1) <= metric(7, rx_counts(0));
                when 4 =>
                  extra_payload(0) <= metric(8, rx_counts(1));
                  extra_payload(1) <= metric(9, rx_counts(2));
                when 5 =>
                  extra_payload(0) <= metric(10, rx_counts(3));
                  extra_payload(1) <= metric(11, rx_counts(4));
                when 6 =>
                  sampled_bank <= 0;
                  extra_payload(0) <= observed_health(47 downto 0);
                  extra_payload(1) <= observed_health(95 downto 48);
                when 7 =>
                  sampled_bank <= 1;
                  extra_payload(0) <= observed_health(143 downto 96);
                  extra_payload(1) <= observed_health(191 downto 144);
              end case;
              health_slot <= (health_slot+1) mod 8;
            elsif dequeue then
              extra_payload <= event_records(head);
              head <= (head+1) mod EVENT_QUEUE_DEPTH;
            elsif health_timer = HEALTH_INTERVAL-1 or health_bank = 2 then
              -- Byte 7 marks the 100 us event schema. Keep a health report
              -- available even with a continuously full event queue.
              sampled_bank <= 2;
              if OBSERVATION_INPUTS then
                extra_payload(0) <= x"0200" & std_ulogic_vector(periods+1);
                extra_payload(1) <= x"0201" & std_ulogic_vector(missed);
              else
                extra_payload(0) <= x"0100" & std_ulogic_vector(periods+1);
                extra_payload(1) <= x"0101" & std_ulogic_vector(missed);
              end if;
              if health_timer /= HEALTH_INTERVAL-1 then health_bank <= 0; end if;
            else
              sampled_bank <= health_bank;
              extra_payload(0) <= observed_health(health_bank*96+47 downto health_bank*96);
              extra_payload(1) <= observed_health(health_bank*96+95 downto health_bank*96+48);
              health_bank <= health_bank+1;
            end if;
          end if;
        else timer <= timer+1; end if;
        if EXTENDED_DIAGNOSTICS and observed_event(55 downto 48) /= x"00" then
          event_seq <= event_seq+1;
        end if;
        if retain_first then
          first_loss(0) <= event_flags & std_ulogic_vector(event_seq) & std_ulogic_vector(ticks);
          first_loss(1) <= event_context;
          first_valid <= true;
        elsif EXTENDED_DIAGNOSTICS and report_input then
          if queued < EVENT_QUEUE_DEPTH or dequeue then
            event_records(tail)(0) <= observed_event(55 downto 48) & std_ulogic_vector(event_seq) & std_ulogic_vector(ticks);
            event_records(tail)(1) <= observed_event(47 downto 0);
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
              if EXTENDED_DIAGNOSTICS and OBSERVATION_INPUTS then
                frame.data(4+byte_index) <= std_logic_vector(BUILD_ID(byte_index*8+7 downto byte_index*8));
              else
                frame.data(4+byte_index) <= std_logic_vector(BASE_BUILD_ID(byte_index*8+7 downto byte_index*8));
              end if;
            end loop;
          elsif page >= 9 then
            if extra_root then
              frame.data(0) <= x"32";
            elsif extra_first then
              frame.data(0) <= std_logic_vector(to_unsigned(16#30#+page-9, 8));
            elsif extra_event then
              frame.data(0) <= std_logic_vector(to_unsigned(16#28#+page-9, 8));
            elsif sampled_bank = 2 then
              frame.data(0) <= x"2E";
            else
              frame.data(0) <= std_logic_vector(to_unsigned(16#2A#+2*sampled_bank+page-9, 8));
            end if;
            frame.data(1) <= std_logic_vector(sequence_number);
            value := extra_payload(page-9);
            for byte_index in 0 to 5 loop
              frame.data(2+byte_index) <= std_logic_vector(value(byte_index*8+7 downto byte_index*8));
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
    dropped_full => tx_full, dropped_stale => tx_stale);
end architecture;
