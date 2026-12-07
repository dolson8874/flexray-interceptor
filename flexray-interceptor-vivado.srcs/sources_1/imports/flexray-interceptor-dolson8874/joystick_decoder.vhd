library ieee;
use ieee.numeric_std.all;
use ieee.std_logic_1164.all;
library xpm;
use xpm.vcomponents.all;

entity joystick_decoder is
  generic (
    ENABLE_CAN_TELEMETRY : boolean := false;
    ENABLE_CRUISE_HUD : boolean := false;
    HUD_PERIOD_CYCLES : positive := 320000;
    HUD_TIMEOUT_CYCLES : positive := 1280000
  );
  port (
    clk    : in std_ulogic;
    rst    : in std_ulogic;
    rx     : in std_ulogic;
    tx     : out std_ulogic;
    torque : out std_ulogic_vector(13 downto 0);
    sign   : out std_ulogic_vector(8 downto 0);
    enable : out std_ulogic;
    relay  : out std_ulogic;
    enCan  : out std_ulogic;
    debug  : out std_ulogic;
    telemetry_valid : in std_ulogic := '0';
    telemetry_data : in std_ulogic_vector(78 downto 0) := (others => '0');
    telemetry_ready : out std_ulogic := '0';
    hud_src_clk : in std_ulogic := '0';
    cruise_hud_sample : in std_ulogic_vector(17 downto 0) := (others => '0');
    diag_event : out std_ulogic_vector(55 downto 0);
    diag_rx_counts : out std_ulogic_vector(79 downto 0));
end joystick_decoder;

architecture syn of joystick_decoder is

  -- Poly 0x1D, crc 8bit, data 32bit  
  function crc8_4(
    crcIn : in std_ulogic_vector(7 downto 0);
    data  : in std_ulogic_vector(31 downto 0))

    return std_ulogic_vector is
    variable crcOut : std_ulogic_vector(7 downto 0);

  begin
    crcOut(0) := crcIn(0) xor crcIn(1) xor crcIn(4) xor crcIn(7) xor data(0) xor data(4) xor data(5) xor data(6) xor data(10) xor data(13) xor data(15) xor data(16) xor data(17) xor data(24) xor data(25) xor data(28) xor data(31);
    crcOut(1) := crcIn(1) xor crcIn(2) xor crcIn(5) xor data(1) xor data(5) xor data(6) xor data(7) xor data(11) xor data(14) xor data(16) xor data(17) xor data(18) xor data(25) xor data(26) xor data(29);
    crcOut(2) := crcIn(0) xor crcIn(1) xor crcIn(2) xor crcIn(3) xor crcIn(4) xor crcIn(6) xor crcIn(7) xor data(0) xor data(2) xor data(4) xor data(5) xor data(7) xor data(8) xor data(10) xor data(12) xor data(13) xor data(16) xor data(18) xor data(19) xor data(24) xor data(25) xor data(26) xor data(27) xor data(28) xor data(30) xor data(31);
    crcOut(3) := crcIn(0) xor crcIn(2) xor crcIn(3) xor crcIn(5) xor data(0) xor data(1) xor data(3) xor data(4) xor data(8) xor data(9) xor data(10) xor data(11) xor data(14) xor data(15) xor data(16) xor data(19) xor data(20) xor data(24) xor data(26) xor data(27) xor data(29);
    crcOut(4) := crcIn(0) xor crcIn(3) xor crcIn(6) xor crcIn(7) xor data(0) xor data(1) xor data(2) xor data(6) xor data(9) xor data(11) xor data(12) xor data(13) xor data(20) xor data(21) xor data(24) xor data(27) xor data(30) xor data(31);
    crcOut(5) := crcIn(1) xor crcIn(4) xor crcIn(7) xor data(1) xor data(2) xor data(3) xor data(7) xor data(10) xor data(12) xor data(13) xor data(14) xor data(21) xor data(22) xor data(25) xor data(28) xor data(31);
    crcOut(6) := crcIn(2) xor crcIn(5) xor data(2) xor data(3) xor data(4) xor data(8) xor data(11) xor data(13) xor data(14) xor data(15) xor data(22) xor data(23) xor data(26) xor data(29);
    crcOut(7) := crcIn(0) xor crcIn(3) xor crcIn(6) xor data(3) xor data(4) xor data(5) xor data(9) xor data(12) xor data(14) xor data(15) xor data(16) xor data(23) xor data(24) xor data(27) xor data(30);
    return crcOut xor x"CC";
  end;
  -- 500kbps 4000 Hz/10ms, 400000/1sec
  -- 800kbps 6400 Hz/10ms, 640000/1sec
  constant COUNTS_IN_10_MS : integer := 64000; -- 10ms
  constant NUM_MS_TO_DELAY : integer := 20;    -- 200ms

  signal msg        : work.can.message;
  signal ready      : std_ulogic;
  signal relay_ctrl : std_ulogic;

  signal idone    : std_ulogic;
  signal ibusy    : std_ulogic;
  signal omsg     : work.can.message;
  signal ready_tx : std_ulogic;
  signal tx_can_rx, tx_can_tx, active_tx, ack_allowed : std_ulogic;
  signal tx_success, tx_arblost, tx_ackerr, tx_biterr : std_ulogic;
  signal tx_state, tx_retries : std_ulogic_vector(3 downto 0);
  signal hud_valid, hud_taken, telemetry_accept : std_ulogic;
  signal hud_payload : std_ulogic_vector(63 downto 0);
  attribute MARK_DEBUG : string;
  attribute MARK_DEBUG of tx_success, tx_arblost, tx_ackerr, tx_biterr, tx_state, tx_retries : signal is "TRUE";

  signal can_received    : std_ulogic;
  signal counter_10ms_en : std_ulogic;
  signal ms_delay_done   : std_ulogic;
  
  signal enable_alive       : std_ulogic := '0';  
  signal diag_accept_hud, diag_accept_steer : std_ulogic;
  signal diag_hud_counter : std_ulogic_vector(7 downto 0);
  signal diag_reject : std_ulogic_vector(4 downto 0);
  signal enable_wd_counter  : integer range 0 to 1000 := 0; 
  constant ENABLE_WD_LIMIT  : integer := 10;  -- 10 * 10ms = 60ms  
  constant ENABLE_RELAY_CTRL : boolean := false;
  
  signal hb_cnt   : integer range 0 to 49 := 0;  -- 100 * 10ms = 1000ms 
  signal hb_led   : std_ulogic := '0';  

begin
  assert not ENABLE_CRUISE_HUD or ENABLE_CAN_TELEMETRY
    report "Cruise HUD requires the CAN transmitter" severity failure;

  cruise_hud_enabled : if ENABLE_CRUISE_HUD generate
    signal source_reset, dest_reset, full, empty, wr_busy, rd_busy : std_logic;
    signal wr_en, rd_en, previous_valid : std_logic := '0';
    signal fifo_data : std_logic_vector(16 downto 0);
    signal latest : std_ulogic_vector(16 downto 0) := (others => '0');
    signal age : natural range 0 to HUD_TIMEOUT_CYCLES := HUD_TIMEOUT_CYCLES;
    signal cooldown : natural range 0 to HUD_PERIOD_CYCLES-1 := 0;
    signal counter : unsigned(3 downto 0) := (others => '0');
    signal protected_bytes : std_ulogic_vector(31 downto 0);
  begin
    src_reset_sync : xpm_cdc_async_rst
      generic map (DEST_SYNC_FF => 4, RST_ACTIVE_HIGH => 1)
      port map (src_arst => rst, dest_clk => hud_src_clk, dest_arst => source_reset);
    dst_reset_sync : xpm_cdc_async_rst
      generic map (DEST_SYNC_FF => 4, RST_ACTIVE_HIGH => 1)
      port map (src_arst => rst, dest_clk => clk, dest_arst => dest_reset);

    -- The destination continuously drains samples, independently of CAN TX.
    -- Only the latest complete HUD sample participates in the next report.
    samples : xpm_fifo_async
      generic map (
        FIFO_MEMORY_TYPE => "distributed", FIFO_WRITE_DEPTH => 16,
        WRITE_DATA_WIDTH => 17, READ_DATA_WIDTH => 17, READ_MODE => "fwft",
        FIFO_READ_LATENCY => 0, CDC_SYNC_STAGES => 3, USE_ADV_FEATURES => "0000",
        SIM_ASSERT_CHK => 1)
      port map (
        sleep => '0', rst => source_reset, wr_clk => hud_src_clk, wr_en => wr_en,
        din => std_logic_vector(cruise_hud_sample(16 downto 0)), full => full, wr_rst_busy => wr_busy,
        rd_clk => clk, rd_en => rd_en, dout => fifo_data,
        empty => empty, rd_rst_busy => rd_busy, prog_full => open,
        wr_data_count => open, overflow => open, almost_full => open,
        wr_ack => open, prog_empty => open, rd_data_count => open, underflow => open,
        almost_empty => open, data_valid => open, injectsbiterr => '0',
        injectdbiterr => '0', sbiterr => open, dbiterr => open);
    process(hud_src_clk)
    begin
      if rising_edge(hud_src_clk) then
        if source_reset = '1' then previous_valid <= '0';
        else previous_valid <= cruise_hud_sample(17);
        end if;
      end if;
    end process;
    wr_en <= cruise_hud_sample(17) and not previous_valid and not full and not wr_busy and not source_reset;
    rd_en <= not empty and not rd_busy and not dest_reset;
    hud_valid <= '1' when cooldown = 0 and age < HUD_TIMEOUT_CYCLES and
                          dest_reset = '0' and rd_en = '0' else '0';
    protected_bytes <= latest(16 downto 13) & std_ulogic_vector(counter) &
                       "000" & latest(12 downto 8) & latest(7 downto 0) & x"00";
    hud_payload <= crc8_4(x"00", protected_bytes) & protected_bytes & x"000000";
    process(clk)
    begin
      if rising_edge(clk) then
        if dest_reset = '1' then
          latest <= (others => '0'); age <= HUD_TIMEOUT_CYCLES;
          cooldown <= 0; counter <= (others => '0');
        else
          if rd_en = '1' then
            latest <= std_ulogic_vector(fifo_data); age <= 0;
          elsif age < HUD_TIMEOUT_CYCLES then
            age <= age + 1;
          end if;
          if hud_taken = '1' then
            cooldown <= HUD_PERIOD_CYCLES - 1; counter <= counter + 1;
          elsif cooldown > 0 then
            cooldown <= cooldown - 1;
          end if;
        end if;
      end if;
    end process;
  end generate;

  cruise_hud_disabled : if not ENABLE_CRUISE_HUD generate
    hud_valid <= '0'; hud_payload <= (others => '0');
  end generate;

  ack_allowed <= not active_tx;
  rx_obj : entity work.can_rx port map (
    clk => clk, rst => rst, rx => rx, ready => ready, msg => msg,
    tx => tx_can_rx, debug => open, ack_enable => ack_allowed);
  tx <= tx_can_tx and tx_can_rx;
  telemetry_enabled : if ENABLE_CAN_TELEMETRY generate
    tx_obj : entity work.can_tx port map (
      clk => clk, rst => rst, rx => rx, ready => ready_tx, msg => omsg,
      busy => ibusy, tx => tx_can_tx, done => idone, active => active_tx,
      success => tx_success, dbg_state => tx_state, dbg_arblost => tx_arblost,
      dbg_ack_err => tx_ackerr, dbg_bit_err => tx_biterr, retry_count => tx_retries);
    hud_taken <= hud_valid and not ibusy and not ready_tx and not rst;
    telemetry_accept <= not hud_valid and not ibusy and not ready_tx and not rst;
    telemetry_ready <= telemetry_accept;
    schedule_tx : process(clk, rst)
    begin
      if rst = '1' then
        ready_tx <= '0'; omsg.id <= (others => '0');
        omsg.len <= (others => '0'); omsg.dat <= (others => '0');
      elsif rising_edge(clk) then
        ready_tx <= '0';
        if hud_taken = '1' then
          omsg.id <= std_ulogic_vector(to_unsigned(16#1FB#, 11));
          omsg.len <= "1000";
          omsg.dat <= hud_payload;
          ready_tx <= '1';
        elsif telemetry_valid = '1' and telemetry_accept = '1' then
          omsg.id <= telemetry_data(78 downto 68);
          omsg.len <= telemetry_data(67 downto 64);
          omsg.dat <= telemetry_data(63 downto 0); ready_tx <= '1';
        end if;
      end if;
    end process;
  end generate;
  telemetry_disabled : if not ENABLE_CAN_TELEMETRY generate
    tx_can_tx <= '1'; active_tx <= '0'; telemetry_ready <= '0'; hud_taken <= '0';
  end generate;

  -- debug <= not can_received;
  debug <= hb_led;
  relay <= relay_ctrl when ENABLE_RELAY_CTRL else '0';
  enCan <= '0'; -- CAN_SANDBY

  timebase : process (clk, rst)
    variable counter : integer range 0 to COUNTS_IN_10_MS := 0;

  begin
    if rst = '1' then
      counter := 0;
      counter_10ms_en <= '0';
    elsif rising_edge(clk) then
      counter_10ms_en <= '0';
      if counter < (COUNTS_IN_10_MS - 1) then
        counter := counter + 1;
      else
        counter_10ms_en <= '1';
        counter := 0;
      end if;
    end if;
  end process timebase;
  -- canbus health check for flexray bypass relay 
  manage_relay : process (clk, rst)
    variable ms_delay : integer range 0 to NUM_MS_TO_DELAY := 0;
  begin
    if rst = '1' then
      relay_ctrl <= '1'; -- active low
      ms_delay := 0;
    elsif rising_edge(clk) then

      if can_received = '1' then
        relay_ctrl <= '0'; -- active low
        ms_delay := 0;

      else

        if counter_10ms_en = '1' then
          if ms_delay < (NUM_MS_TO_DELAY - 1) then
            ms_delay := ms_delay + 1;
          else
            relay_ctrl <= '1';
            ms_delay := 0;
          end if;
        end if;
        -- debug <= blinker;
      end if;

    end if;
  end process;

  check_can : process (clk, rst)
    variable prev_counter : std_ulogic_vector(7 downto 0);
    variable crc_data     : std_ulogic_vector(7 downto 0);
  begin
    if rst = '1' then
      -- Reset stuff
      torque       <= (others => '0');
      sign         <= (others => '0');
      enable       <= '0';
      can_received <= '0';
      prev_counter := (others => '0');
      crc_data     := (others => '0');
      enable_alive <= '0';
      enable_wd_counter <= 0;
      diag_accept_hud <= '0'; diag_accept_steer <= '0';
      diag_hud_counter <= (others => '0'); diag_reject <= (others => '0');
      
    elsif rising_edge(clk) then
      diag_accept_hud <= '0'; diag_accept_steer <= '0'; diag_reject <= (others => '0');
      
      -- Recv message on ready
      if ready = '1' then
        if msg.id = b"00111110000" or  msg.id = b"00111111001" then
          crc_data := crc8_4(b"00000000", msg.dat(55 downto 24));

          if msg.id = b"00111110000" then -- 0x1F0 LKAS AngleTorque

          -- can frame_id 0x1F0
          -- # steer offset 9000 0x2328
          -- #       crc   counter     en torq  torq        
          -- #       0      1     2     3        4     5     6     7
          -- dat = [ 0xeb, 0xff, 0xff, 0x23,    0x28, 0x00, 0x00, 0x00 ]
          --        63~56  55~48 47~40 39~32   31~24  23~16 15~8  7~0

            if unsigned(msg.len) = 8 and crc_data = msg.dat(63 downto 56) then
            -- Decode msg from the joystick
              torque <= msg.dat(37 downto 24);
              enable <= msg.dat(39);
              enable_alive <= '1'; 
              diag_accept_steer <= '1';
            else
              if unsigned(msg.len) /= 8 then diag_reject(4) <= '1';
              else diag_reject(3) <= '1'; end if;
              enable <= '0';
            end if;

          else  -- if msg.id = b"00111111001" then -- 0x1F9   HUD msg			
          -- can frame_id 0x1F9
          -- # steer offset 9000 0x2328
          -- #       crc   counter     en torq              HUD
          -- #       0      1     2     3        4     5     6     7
          -- dat = [ 0xeb, 0xff, 0xff, 0x23,    0x28, 0x00, 0x00, 0x00 ]
          --        63~56  55~48 47~40 39~32   31~24  23~16 15~8  7~0

            if unsigned(msg.len) = 8 and crc_data = msg.dat(63 downto 56) then

              -- Decode msg from the joystick
              sign   <= relay_ctrl & msg.dat(15 downto 8);

            else
              if unsigned(msg.len) /= 8 then diag_reject(1) <= '1';
              else diag_reject(0) <= '1'; end if;
              enable <= '0';
            end if;

            -- Only a valid application message with a changed counter can
            -- refresh bus health. A corrupt message cannot advance history.
            can_received <= '0';
            if crc_data = msg.dat(63 downto 56) and unsigned(msg.len) = 8 then
              if prev_counter /= msg.dat(55 downto 48) then
                can_received <= '1';
                prev_counter := msg.dat(55 downto 48);
                diag_accept_hud <= '1';
                diag_hud_counter <= msg.dat(55 downto 48);
              else
                diag_reject(2) <= '1';
              end if;
            end if;
          end if;

        else
         --radar data
        end if;

      else
        can_received <= '0';
      end if;
      
      -- check 0x1F0 50hz , 20ms
      if counter_10ms_en = '1' then
        if enable_alive = '1' then
          enable_wd_counter <= 0;
        elsif enable_wd_counter < ENABLE_WD_LIMIT then
          enable_wd_counter <= enable_wd_counter + 1;
        end if;

        if enable_wd_counter = ENABLE_WD_LIMIT then
          enable <= '0';  
        end if;
        
        enable_alive <= '0';
      end if;
  
  
      if relay_ctrl = '1' then
        enable <= '0';
        sign(7) <= '0';
      end if;
       
      sign(8) <= relay_ctrl;
      
    end if;
  end process;

  -- Receiver observations are exported only to diagnostics.
  diag_rx : process (clk, rst)
    type counts_t is array (0 to 4) of unsigned(15 downto 0);
    variable counts : counts_t;
    variable hud_age, steer_age : unsigned(15 downto 0);
    variable hud_counter : std_ulogic_vector(7 downto 0);
    variable prior_relay, steer_expired : std_ulogic;
    variable causes : std_ulogic_vector(7 downto 0);
  begin
    if rst = '1' then
      counts := (others => (others => '0'));
      hud_age := x"FFFF"; steer_age := x"FFFF";
      hud_counter := (others => '0');
      prior_relay := '1'; steer_expired := '0';
      diag_event <= (others => '0'); diag_rx_counts <= (others => '0');
    elsif rising_edge(clk) then
      causes := (others => '0');
      if prior_relay = '0' and relay_ctrl = '1' then causes(6) := '1'; end if;
      prior_relay := relay_ctrl;
      if counter_10ms_en = '1' then
        if enable_wd_counter = ENABLE_WD_LIMIT then
          if steer_expired = '0' and steer_age /= x"FFFF" then causes(7) := '1'; end if;
          steer_expired := '1';
        else
          steer_expired := '0';
        end if;
      end if;
      if causes /= x"00" then
        diag_event <= causes & "00000" & relay_ctrl & "00" &
          std_ulogic_vector(steer_age) & std_ulogic_vector(hud_age) & hud_counter;
      else
        diag_event <= (others => '0');
      end if;

      if diag_accept_hud = '1' then
        hud_age := (others => '0');
        hud_counter := diag_hud_counter;
      elsif counter_10ms_en = '1' and hud_age < x"FFFE" then hud_age := hud_age+1; end if;
      if diag_accept_steer = '1' then steer_age := (others => '0');
      elsif counter_10ms_en = '1' and steer_age < x"FFFE" then steer_age := steer_age+1; end if;
      for i in counts'range loop
        if diag_reject(i) = '1' and counts(i) /= x"FFFF" then counts(i) := counts(i)+1; end if;
        diag_rx_counts(i*16+15 downto i*16) <= std_ulogic_vector(counts(i));
      end loop;
    end if;
  end process;
  
  heartbeat : process(clk, rst)
  begin
    if rst = '1' then
      hb_cnt <= 0;
      hb_led <= '0';
    elsif rising_edge(clk) then
      if counter_10ms_en = '1' then                 -- 10ms마다 1클럭 펄스
        if hb_cnt = 49 then                         -- 100 * 10ms = 1s
          hb_cnt <= 0;
          hb_led <= not hb_led;                     -- 1초마다 토글(0.5Hz 깜빡임)
        else
          hb_cnt <= hb_cnt + 1;
        end if;
      end if;
    end if;
  end process heartbeat;  

end architecture syn;
