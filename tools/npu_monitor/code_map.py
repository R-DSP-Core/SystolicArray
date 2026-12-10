"""Snapshot ELF disassembly and DWARF source mappings for reproducible replay."""
from bisect import bisect_left
import json
from pathlib import Path
import re
import shutil
import subprocess


def find_tool(names):
    for name in names:
        tool = shutil.which(name)
        if tool:
            return tool
    raise RuntimeError('Missing tool: ' + ' / '.join(names))


def annotate_custom(raw, assembly):
    if len(raw) != 4:
        return assembly
    word = int.from_bytes(bytes(raw), 'little')
    if word & 0x7f == 0x0b and (word >> 12) & 7 == 0:
        name = {0: 'npu_config', 1: 'npu_size', 2: 'npu_compute'}.get(word >> 25)
        if name:
            rd, rs1, rs2 = (word >> 7) & 31, (word >> 15) & 31, (word >> 20) & 31
            return f'{name} x{rd}, x{rs1}, x{rs2}  [custom-0: 0x{word:08x}]'
    return assembly


class CodeMap:
    def __init__(self, bundle=None):
        self.bundle = bundle or {'instructions': [], 'files': {}}
        self.instructions = self.bundle['instructions']
        self.addresses = [x['pc'] for x in self.instructions]
        self.source_lines = {filename: [dict(number=i+1, text=text) for i, text in enumerate(lines)]
                             for filename, lines in self.bundle['files'].items()}

    @classmethod
    def from_elf(cls, elf):
        objdump = find_tool(['llvm-objdump', 'riscv64-unknown-elf-objdump', 'riscv32-unknown-elf-objdump'])
        addr2line = find_tool(['llvm-addr2line', 'riscv64-unknown-elf-addr2line', 'riscv32-unknown-elf-addr2line'])
        text = subprocess.check_output([objdump, '-d', str(elf)], text=True)
        instructions = []
        function = ''
        for line in text.splitlines():
            header = re.match(r'^\s*[0-9a-fA-F]+ <(.+)>:', line)
            if header:
                function = header[1]
            match = re.match(r'^\s*([0-9a-fA-F]+):\s+((?:[0-9a-fA-F]{2}\s+)+)(.*)$', line)
            if match:
                raw = [int(x, 16) for x in match[2].split()]
                instructions.append(dict(pc=int(match[1], 16), function=function,
                    asm=annotate_custom(raw, match[3].strip()), raw=' '.join(f'{b:02x}' for b in raw), file=None, line=0))
            else:
                # GNU objdump may group the whole instruction into one word.
                match = re.match(r'^\s*([0-9a-fA-F]+):\s+([0-9a-fA-F]{8})\s+(.+)$', line)
                if match:
                    raw = list(int(match[2], 16).to_bytes(4, 'little'))
                    instructions.append(dict(pc=int(match[1], 16), function=function,
                        asm=annotate_custom(raw, match[3].strip()), raw=' '.join(f'{b:02x}' for b in raw), file=None, line=0))
        instructions.sort(key=lambda x: x['pc'])
        if not instructions:
            raise RuntimeError('No instructions found in ELF: ' + str(elf))
        result = subprocess.run([addr2line, '-e', str(elf), '-f', '-C'],
            input=''.join(f"0x{x['pc']:x}\n" for x in instructions), text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True).stdout.splitlines()
        files = {}
        for index, instruction in enumerate(instructions):
            if 2 * index + 1 >= len(result):
                break
            function_name, location = result[2*index:2*index+2]
            if function_name != '??':
                instruction['function'] = function_name
            match = re.match(r'^(.*):(\d+)(?:\s.*)?$', location)
            if not match or match[1] in ('??', '?'):
                continue
            filename = match[1]
            instruction.update(file=filename, line=int(match[2]))
            if filename not in files:
                try:
                    files[filename] = Path(filename).read_text(errors='replace').splitlines()
                except OSError:
                    files[filename] = []
        return cls(dict(elf=str(elf), instructions=instructions, files=files))

    @classmethod
    def load(cls, path):
        return cls(json.loads(path.read_text())) if path.is_file() else cls()

    def save(self, path):
        path.write_text(json.dumps(self.bundle, ensure_ascii=False, separators=(',', ':')))

    def check_hex(self, path):
        image = b''.join(int(word, 16).to_bytes(4, 'little') for word in path.read_text().split())
        for instruction in self.instructions:
            raw = bytes.fromhex(instruction.get('raw', ''))
            pc = instruction['pc']
            if raw and image[pc:pc+len(raw)] != raw:
                raise RuntimeError(f'ELF/HEX instruction mismatch at 0x{pc:x}; provide matching firmware and ELF.')

    def lookup(self, pc):
        index = bisect_left(self.addresses, pc)
        if index == len(self.addresses) or self.addresses[index] != pc:
            return dict(available=False, pc=pc, message='此地址没有匹配的 ELF 指令；请提供与 HEX 对应的 --elf。')
        current = self.instructions[index]
        # Stable assembly blocks avoid rebuilding the instruction pane on every
        # adjacent instruction; the source pane always receives the full file.
        block = index // 32 * 32
        assembly = self.instructions[block:block+32]
        filename, line = current['file'], current['line']
        source_lines = self.source_lines.get(filename, [])
        return dict(available=True, pc=pc, current=current, assembly=assembly, source=source_lines,
                    message='' if source_lines else '此指令没有可用源码行；优化代码或缺少调试信息时可能出现。')
