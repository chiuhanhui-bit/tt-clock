# SPDX-FileCopyrightText: © 2026 Han-Hui Chiu
# SPDX-License-Identifier: Apache-2.0
#
# 這些測試只透過晶片的接腳去驗證，不碰內部訊號，
# 所以同一份測試 RTL 模擬和 gate-level 模擬都能跑。

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

CLK_HZ = 32768
SEC = CLK_HZ                      # 一秒等於幾個時脈
PERIOD_NS = round(1e9 / CLK_HZ)   # 30518 ns

# 七段編碼 {g,f,e,d,c,b,a} -> 數字
SEG = {0x3F: 0, 0x06: 1, 0x5B: 2, 0x4F: 3, 0x66: 4,
       0x6D: 5, 0x7D: 6, 0x07: 7, 0x7F: 8, 0x6F: 9}

BTN_MODE, BTN_UP, BTN_ALARM, BTN_STOP = 0, 1, 2, 3


async def reset(dut):
    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 20)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)


async def press(dut, bit):
    """按一次按鍵。必須壓住超過一個 64Hz 取樣週期（512 拍）才會被認到。"""
    dut.ui_in.value = 1 << bit
    await ClockCycles(dut.clk, 1100)
    dut.ui_in.value = 0
    await ClockCycles(dut.clk, 1100)


async def read_display(dut):
    """掃描完整一輪，把六位數字讀回來（沒點亮的位回傳 None）。"""
    digits = [None] * 6
    for _ in range(6 * 64 * 2):
        sel = int(dut.uio_out.value) & 0x3F
        uo = int(dut.uo_out.value) & 0x7F
        if sel and (sel & (sel - 1)) == 0:          # one-hot
            digits[sel.bit_length() - 1] = SEG.get(uo)
        await ClockCycles(dut.clk, 1)
    return digits


@cocotb.test()
async def test_reset_and_tick(dut):
    """重置後歸零，而且一秒真的是 32768 個時脈。"""
    cocotb.start_soon(Clock(dut.clk, PERIOD_NS, unit="ns").start())
    await reset(dut)

    assert int(dut.uio_oe.value) == 0xFF, "uio 八支腳都應該設成輸出"

    assert await read_display(dut) == [0, 0, 0, 0, 0, 0], "重置後應顯示 00 00 00"

    await ClockCycles(dut.clk, 3 * SEC)
    d = await read_display(dut)
    assert d[:5] == [0, 0, 0, 0, 0] and d[5] == 3, f"三秒後應顯示 00 00 03，實際 {d}"


@cocotb.test()
async def test_set_time(dut):
    """MODE 切模式、UP 調整欄位。"""
    cocotb.start_soon(Clock(dut.clk, PERIOD_NS, unit="ns").start())
    await reset(dut)

    await press(dut, BTN_MODE)                       # -> 設定小時
    for _ in range(9):
        await press(dut, BTN_UP)

    await press(dut, BTN_MODE)                       # -> 設定分鐘（小時停止閃爍）
    for _ in range(45):
        await press(dut, BTN_UP)

    await press(dut, BTN_MODE)                       # -> 設定鬧鐘小時
    await press(dut, BTN_MODE)                       # -> 設定鬧鐘分鐘
    await press(dut, BTN_MODE)                       # -> 回到走時

    d = await read_display(dut)
    assert d[0] == 0 and d[1] == 9, f"小時應為 09，實際 {d}"
    assert d[2] == 4 and d[3] == 5, f"分鐘應為 45，實際 {d}"


@cocotb.test()
async def test_alarm(dut):
    """鬧鐘：時間到會響，按 STOP 之後不會再響。"""
    cocotb.start_soon(Clock(dut.clk, PERIOD_NS, unit="ns").start())
    await reset(dut)

    # 鬧鐘預設 06:30，把現在時間調到 06:29
    await press(dut, BTN_MODE)
    for _ in range(6):
        await press(dut, BTN_UP)
    await press(dut, BTN_MODE)
    for _ in range(29):
        await press(dut, BTN_UP)
    for _ in range(3):
        await press(dut, BTN_MODE)                   # 回到走時

    await press(dut, BTN_ALARM)                      # 啟用鬧鐘
    assert (int(dut.uio_out.value) >> 6) & 1 == 1, "鬧鐘指示 LED 應該亮"

    # 還沒到 06:30，蜂鳴器應該完全安靜
    quiet = 0
    for _ in range(2000):
        quiet |= (int(dut.uio_out.value) >> 7) & 1
        await ClockCycles(dut.clk, 1)
    assert quiet == 0, "時間還沒到就響了"

    await ClockCycles(dut.clk, 61 * SEC)             # 走到 06:30

    ones = 0
    for _ in range(4096):
        ones += (int(dut.uio_out.value) >> 7) & 1
        await ClockCycles(dut.clk, 1)
    assert 100 < ones < 3996, f"蜂鳴器應該輸出方波，實際高電位 {ones}/4096 拍"

    await press(dut, BTN_STOP)
    ones = 0
    for _ in range(4096):
        ones += (int(dut.uio_out.value) >> 7) & 1
        await ClockCycles(dut.clk, 1)
    assert ones == 0, "按了 STOP 之後應該完全安靜"
