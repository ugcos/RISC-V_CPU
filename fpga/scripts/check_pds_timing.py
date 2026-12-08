"""Reject failed/unclear Check Timing and unsafe clock interactions, not just WNS.

Input is a real PDS report_timing directory with original XML report_db files.
The async button is the sole scoped IO-delay exception for the local board.
"""
import argparse
from pathlib import Path
import re
import xml.etree.ElementTree as ET

p = argparse.ArgumentParser()
p.add_argument('directory')
p.add_argument('--async-button', action='store_true')
a = p.parse_args()
base = Path(a.directory)
table = ET.parse(base / 'report_db/check_timing_summary.db')
issues = {}
for row in table.findall('./table/row'):
    key, value = [data.text for data in row.findall('data')]
    issues[key] = int(value)
assert set(issues) == {'no_clock', 'virtual_clock', 'unexpandable_clocks',
    'no_input_delay', 'no_output_delay', 'partial_input_delay', 'partial_output_delay',
    'io_min_max_delay_consistency', 'input_delay_assigned_to_clock', 'loops', 'latch_loops', 'latchs'}, issues
assert issues.get('loops') == 0, f"PDS combinational loops={issues.get('loops')}"
allowed = {'virtual_clock': 1}
if a.async_button:
    allowed['no_input_delay'] = 1
    detail = table.find('.//table[@id="no_input_delay_detailed_report"]')
    assert detail is not None and [d.text for d in detail.findall('./row/row/data')] == ['key_n_i']
    # PDS Windows text reports encode the infinity symbol in the local code
    # page (GB18030 here); XML declares UTF-8 independently. Decode strictly.
    exceptions = next(base.glob('*_exception.rtr')).read_text(encoding='gb18030')
    endpoints = set()
    for line in exceptions.splitlines():
        if line.startswith('Endpoint'):
            endpoints.add(line.split(':', 1)[1].strip())
    assert endpoints == {'u_board/u_control/key_meta_q/opit_0_inv_srl/D'}, endpoints
for key, number in issues.items():
    assert number == allowed.get(key, 0), f'Unreviewed Check Timing: {key}={number}'
interaction = ET.parse(base / 'report_db/report_clock_interaction.db')
rows = interaction.findall('./table/row')
assert len(rows) == 1, 'Missing or additional clock interaction requires review'
for row in rows:
    values = [data.text for data in row.findall('data')]
    assert values[:2] == ['cpu_clk', 'cpu_clk'], values
    assert values[2:4] == ['YES', 'Timed'], values
    assert float(values[4]) >= 0 and float(values[8]) >= 0, values
    assert int(values[6]) == int(values[10]) == 0, values
timing = (base / 'board_build.rtr').read_text()
assert 'Design Summary : All Constraints Met.' in timing
assert re.search(r'Device\s+: PG2L100H\b', timing)
assert re.search(r'Speed Grade\s+: -6\b', timing)
assert re.search(r'Package\s+: FBG676\b', timing)
assert re.search(r'cpu_clk\s+10\.0000\s+.*Generated \(board_ref\)', timing)
for corner in ('Slow', 'Fast'):
    for category in ('Setup', 'Hold', 'Recovery', 'Removal', 'Skew', 'Minimum Pulse Width'):
        section = timing.split(f'{category} Summary({corner} Corner):', 1)[1].split('====', 1)[0]
        lines = [line for line in section.splitlines() if re.match(r'\s*cpu_clk\s+', line)]
        if category in ('Setup', 'Hold', 'Minimum Pulse Width'):
            assert len(lines) == 1, (category, corner, section)
        # Empty recovery/removal/skew sections have no applicable constrained
        # paths. Save/review their original reports; do not invent zero slack.
        for line in lines:
            fields = line.split()
            offset = 2 if fields[1] == 'cpu_clk' else 1
            assert float(fields[offset]) >= 0 and float(fields[offset+1]) == 0
            assert int(fields[offset+2]) == 0 and int(fields[offset+3]) > 0, line
print('PASS Check Timing: zero loops/latches/no_clock/partial delays; clock interactions timed with nonnegative setup/hold')
