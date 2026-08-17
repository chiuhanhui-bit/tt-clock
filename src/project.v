/*
 * Tiny Tapeout - 六位數七段顯示電子鐘（含鬧鐘）
 * Copyright (c) 2026 Han-Hui Chiu
 * SPDX-License-Identifier: Apache-2.0
 *
 * ---------------------------------------------------------------------------
 * 設計概要
 * ---------------------------------------------------------------------------
 * 系統時脈 (clk) 預期為 32768 Hz —— 就是石英錶用的那個頻率。
 * 選這個數字的理由：32768 = 2^15，所以「一秒」只要用一個 15-bit 計數器
 * 數到滿就好，不需要任何除法器，非常省面積。
 *
 * 從同一個計數器身上，我們順便免費拿到其他需要的頻率
 * （計數器的第 n 個 bit 本身就是一個 f/2^(n+1) 的方波）：
 *
 *   div[4]  -> 1024 Hz  蜂鳴器音調
 *   div[5]  ->  512 Hz  七段顯示器掃描節拍（6 位數 -> 約 85 Hz 更新，不閃爍）
 *   div[8]  ->   64 Hz  按鍵取樣（順便當作去彈跳 debounce）
 *   div[13] ->    2 Hz  鬧鐘嗶嗶的斷續節奏
 *   div[14] ->    1 Hz  設定模式時欄位閃爍 / 冒號閃爍
 *
 * ---------------------------------------------------------------------------
 * 腳位配置
 * ---------------------------------------------------------------------------
 * 輸入 ui_in:
 *   [0] MODE     切換模式（走時 -> 設時 -> 設分 -> 設鬧鐘時 -> 設鬧鐘分 -> 走時）
 *   [1] UP       把目前選到的欄位 +1
 *   [2] ALARM_EN 鬧鐘總開關（按一下切換）
 *   [3] STOP     鬧鐘響的時候按這個停止
 *
 * 輸出 uo_out（接七段顯示器的「段」，共陰極、高電位點亮）:
 *   [0]=a [1]=b [2]=c [3]=d [4]=e [5]=f [6]=g [7]=dp
 *
 * 雙向 uio（全部設為輸出）:
 *   [0]..[5] 位數選擇 DIG0..DIG5，高電位選中
 *            DIG0=時十位 DIG1=時個位 DIG2=分十位 DIG3=分個位 DIG4=秒十位 DIG5=秒個位
 *   [6]      鬧鐘已啟用指示 LED
 *   [7]      蜂鳴器 / Audio Pmod 輸出
 *
 * 注意：晶片的 I/O pad 推不動大電流。位數選擇線請經 NPN 電晶體
 *       （例如 2N3904 + 1k 基極電阻）去拉共陰極，段線串 330R 限流電阻。
 * ---------------------------------------------------------------------------
 */

`default_nettype none

module tt_um_chiuhanhui_bit_clock (
    input  wire [7:0] ui_in,    // 專用輸入
    output wire [7:0] uo_out,   // 專用輸出
    input  wire [7:0] uio_in,   // 雙向：輸入路徑
    output wire [7:0] uio_out,  // 雙向：輸出路徑
    output wire [7:0] uio_oe,   // 雙向：致能（1=輸出）
    input  wire       ena,      // 設計被選中時為 1，可忽略
    input  wire       clk,      // 時脈，預期 32768 Hz
    input  wire       rst_n     // 低電位重置
);

  // ==========================================================================
  // 1. 分頻器：全機唯一的時間基準
  // ==========================================================================
  reg [14:0] div;
  wire       tick_1hz = (div == 15'h7FFF);   // 每秒觸發一次，只維持一個時脈週期

  always @(posedge clk) begin
    if (!rst_n) div <= 15'd0;
    else        div <= div + 15'd1;
  end

  wire scan_tick = (div[5:0] == 6'd0);       // 512 Hz，換下一位數
  wire btn_tick  = (div[8:0] == 9'd0);       //  64 Hz，取樣按鍵
  wire blink     = div[14];                  //   1 Hz 方波
  wire beep_gate = div[13];                  //   2 Hz 方波
  wire tone      = div[4];                   // 1024 Hz 方波

  // ==========================================================================
  // 2. 按鍵處理：同步 -> 慢速取樣（去彈跳）-> 邊緣偵測
  // ==========================================================================
  // 機械按鍵按下時會抖動約 10ms。用 64 Hz（15.6ms）去取樣，抖動自然被濾掉，
  // 比做一個真正的 debounce 計數器省很多面積。
  reg [3:0] btn_meta, btn_sync, btn_prev;

  always @(posedge clk) begin
    if (!rst_n) begin
      btn_meta <= 4'd0;
      btn_sync <= 4'd0;
      btn_prev <= 4'd0;
    end else begin
      btn_meta <= ui_in[3:0];      // 第一級同步（避免 metastability）
      if (btn_tick) begin
        btn_sync <= btn_meta;      // 第二級 + 慢速取樣
        btn_prev <= btn_sync;      // 保存上一次的值，用來抓上升緣
      end
    end
  end

  // 只在 btn_tick 那一拍產生脈衝，所以按一次只會動作一次
  wire [3:0] btn_rise = btn_tick ? (btn_sync & ~btn_prev) : 4'd0;
  wire ev_mode  = btn_rise[0];
  wire ev_up    = btn_rise[1];
  wire ev_alarm = btn_rise[2];
  wire ev_stop  = btn_rise[3];

  // ==========================================================================
  // 3. 模式狀態機
  // ==========================================================================
  localparam M_RUN  = 3'd0;  // 正常走時
  localparam M_SETH = 3'd1;  // 設定「時」
  localparam M_SETM = 3'd2;  // 設定「分」
  localparam M_ALH  = 3'd3;  // 設定鬧鐘「時」
  localparam M_ALM  = 3'd4;  // 設定鬧鐘「分」

  reg [2:0] mode;

  always @(posedge clk) begin
    if (!rst_n)       mode <= M_RUN;
    else if (ev_mode) mode <= (mode == M_ALM) ? M_RUN : mode + 3'd1;
  end

  // ==========================================================================
  // 4. 時間暫存器（全部用 BCD，顯示時就不必做二進位轉十進位）
  // ==========================================================================
  reg [3:0] s_lo, m_lo, h_lo;   // 個位 0-9
  reg [2:0] s_hi, m_hi;         // 秒/分十位 0-5
  reg [1:0] h_hi;               // 時十位 0-2

  reg [3:0] a_m_lo, a_h_lo;     // 鬧鐘時間
  reg [2:0] a_m_hi;
  reg [1:0] a_h_hi;
  reg       alarm_en;

  wire sec_max  = (s_hi == 3'd5) && (s_lo == 4'd9);   // 59
  wire min_max  = (m_hi == 3'd5) && (m_lo == 4'd9);   // 59
  wire hour_max = (h_hi == 2'd2) && (h_lo == 4'd3);   // 23

  // 設定模式下，UP 鍵作用在哪個欄位
  wire up_hour  = ev_up && (mode == M_SETH);
  wire up_min   = ev_up && (mode == M_SETM);
  wire up_a_hr  = ev_up && (mode == M_ALH);
  wire up_a_min = ev_up && (mode == M_ALM);

  // --- 秒 ---
  always @(posedge clk) begin
    if (!rst_n) begin
      s_lo <= 4'd0; s_hi <= 3'd0;
    end else if (up_min || up_hour) begin
      // 對時的時候把秒歸零，這是一般時鐘的習慣做法
      s_lo <= 4'd0; s_hi <= 3'd0;
    end else if (tick_1hz) begin
      if (sec_max)          begin s_lo <= 4'd0; s_hi <= 3'd0;          end
      else if (s_lo == 4'd9) begin s_lo <= 4'd0; s_hi <= s_hi + 3'd1;  end
      else                   begin s_lo <= s_lo + 4'd1;                end
    end
  end

  // --- 分 ---
  wire min_inc = (tick_1hz && sec_max) || up_min;
  always @(posedge clk) begin
    if (!rst_n) begin
      m_lo <= 4'd0; m_hi <= 3'd0;
    end else if (min_inc) begin
      if (min_max)           begin m_lo <= 4'd0; m_hi <= 3'd0;         end
      else if (m_lo == 4'd9) begin m_lo <= 4'd0; m_hi <= m_hi + 3'd1;  end
      else                   begin m_lo <= m_lo + 4'd1;                end
    end
  end

  // --- 時 ---
  wire hour_inc = (tick_1hz && sec_max && min_max) || up_hour;
  always @(posedge clk) begin
    if (!rst_n) begin
      h_lo <= 4'd0; h_hi <= 2'd0;
    end else if (hour_inc) begin
      if (hour_max)          begin h_lo <= 4'd0; h_hi <= 2'd0;         end
      else if (h_lo == 4'd9) begin h_lo <= 4'd0; h_hi <= h_hi + 2'd1;  end
      else                   begin h_lo <= h_lo + 4'd1;                end
    end
  end

  // --- 鬧鐘：分（預設 06:30）---
  always @(posedge clk) begin
    if (!rst_n) begin
      a_m_lo <= 4'd0; a_m_hi <= 3'd3;
    end else if (up_a_min) begin
      if ((a_m_hi == 3'd5) && (a_m_lo == 4'd9)) begin a_m_lo <= 4'd0; a_m_hi <= 3'd0;        end
      else if (a_m_lo == 4'd9)                  begin a_m_lo <= 4'd0; a_m_hi <= a_m_hi + 3'd1; end
      else                                      begin a_m_lo <= a_m_lo + 4'd1;               end
    end
  end

  // --- 鬧鐘：時 ---
  always @(posedge clk) begin
    if (!rst_n) begin
      a_h_lo <= 4'd6; a_h_hi <= 2'd0;
    end else if (up_a_hr) begin
      if ((a_h_hi == 2'd2) && (a_h_lo == 4'd3)) begin a_h_lo <= 4'd0; a_h_hi <= 2'd0;        end
      else if (a_h_lo == 4'd9)                  begin a_h_lo <= 4'd0; a_h_hi <= a_h_hi + 2'd1; end
      else                                      begin a_h_lo <= a_h_lo + 4'd1;               end
    end
  end

  // --- 鬧鐘總開關 ---
  always @(posedge clk) begin
    if (!rst_n)        alarm_en <= 1'b0;
    else if (ev_alarm) alarm_en <= ~alarm_en;
  end

  // ==========================================================================
  // 5. 鬧鐘觸發
  // ==========================================================================
  // alarm_match 在「鬧鐘設定的那一分鐘」內整整成立 60 秒。
  // 我們只在它「剛變成成立」的那一瞬間（上升緣）啟動鬧鈴，
  // 所以按下 STOP 之後，這一分鐘內不會再被重新觸發。
  wire alarm_match = alarm_en
                   && (h_hi == a_h_hi) && (h_lo == a_h_lo)
                   && (m_hi == a_m_hi) && (m_lo == a_m_lo);

  reg match_d;
  reg alarm_active;
  always @(posedge clk) begin
    if (!rst_n) begin
      match_d      <= 1'b0;
      alarm_active <= 1'b0;
    end else begin
      match_d <= alarm_match;
      if (!alarm_match)                   alarm_active <= 1'b0;  // 過了這分鐘自動停
      else if (ev_stop)                   alarm_active <= 1'b0;  // 手動按停
      else if (alarm_match && !match_d)   alarm_active <= 1'b1;  // 上升緣 -> 響
    end
  end

  // 蜂鳴器：1024 Hz 音調，用 2 Hz 斷續 -> 「嗶—嗶—嗶—」
  wire buzzer = alarm_active & beep_gate & tone;

  // ==========================================================================
  // 6. 顯示掃描
  // ==========================================================================
  reg [2:0] digit;                      // 目前正在點亮第幾位（0..5）
  always @(posedge clk) begin
    if (!rst_n)         digit <= 3'd0;
    else if (scan_tick) digit <= (digit == 3'd5) ? 3'd0 : digit + 3'd1;
  end

  // 設定鬧鐘時前四位顯示鬧鐘時間，其餘情況顯示現在時間
  wire show_alarm = (mode == M_ALH) || (mode == M_ALM);

  wire [3:0] d_h_hi = show_alarm ? {2'b00, a_h_hi} : {2'b00, h_hi};
  wire [3:0] d_h_lo = show_alarm ? a_h_lo          : h_lo;
  wire [3:0] d_m_hi = show_alarm ? {1'b0, a_m_hi}  : {1'b0, m_hi};
  wire [3:0] d_m_lo = show_alarm ? a_m_lo          : m_lo;

  reg [3:0] bcd;
  always @(*) begin
    case (digit)
      3'd0:    bcd = d_h_hi;
      3'd1:    bcd = d_h_lo;
      3'd2:    bcd = d_m_hi;
      3'd3:    bcd = d_m_lo;
      3'd4:    bcd = {1'b0, s_hi};
      default: bcd = s_lo;
    endcase
  end

  // --- 什麼時候要熄滅這一位 ---
  // (a) 設定模式下，正在被修改的欄位以 1 Hz 閃爍，讓人知道改的是哪一欄
  // (b) 設定鬧鐘時秒數沒有意義，直接熄掉
  wire field_hour = (mode == M_SETH) || (mode == M_ALH);
  wire field_min  = (mode == M_SETM) || (mode == M_ALM);

  reg blank;
  always @(*) begin
    case (digit)
      3'd0, 3'd1: blank = field_hour & blink;
      3'd2, 3'd3: blank = field_min  & blink;
      default:    blank = show_alarm;
    endcase
  end

  // --- BCD 轉七段（共陰極、高電位點亮）---
  // 位元順序：{g, f, e, d, c, b, a}
  reg [6:0] seg;
  always @(*) begin
    case (bcd)
      4'd0:    seg = 7'b0111111;
      4'd1:    seg = 7'b0000110;
      4'd2:    seg = 7'b1011011;
      4'd3:    seg = 7'b1001111;
      4'd4:    seg = 7'b1100110;
      4'd5:    seg = 7'b1101101;
      4'd6:    seg = 7'b1111101;
      4'd7:    seg = 7'b0000111;
      4'd8:    seg = 7'b1111111;
      4'd9:    seg = 7'b1101111;
      default: seg = 7'b0000000;
    endcase
  end

  // 小數點當「冒號」用：點在第 1 位和第 3 位，隨秒閃爍
  wire dp = (mode == M_RUN) && blink && ((digit == 3'd1) || (digit == 3'd3));

  assign uo_out = blank ? 8'h00 : {dp, seg};

  // 位數選擇：one-hot，高電位選中
  reg [5:0] dig_sel;
  always @(*) begin
    case (digit)
      3'd0:    dig_sel = 6'b000001;
      3'd1:    dig_sel = 6'b000010;
      3'd2:    dig_sel = 6'b000100;
      3'd3:    dig_sel = 6'b001000;
      3'd4:    dig_sel = 6'b010000;
      default: dig_sel = 6'b100000;
    endcase
  end

  assign uio_out = {buzzer, alarm_en, dig_sel};
  assign uio_oe  = 8'hFF;                      // 八支腳全部當輸出

  // 列出沒用到的訊號，避免合成時出現警告
  wire _unused = &{ena, uio_in, ui_in[7:4], 1'b0};

endmodule
