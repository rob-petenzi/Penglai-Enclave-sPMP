"""Configure Penglai sPMP boot artifacts on the shared gem5 baseline board."""

import argparse
from pathlib import Path
from runpy import run_path

import m5

from gem5.resources.resource import (
    BootloaderResource,
    DiskImageResource,
    KernelResource,
)
from gem5.simulate.exit_event import ExitEvent
from gem5.simulate.simulator import Simulator

parser = argparse.ArgumentParser(
    description="Run Penglai sPMP on shared gem5 baseline"
)
parser.add_argument(
    "--buildroot-dir",
    type=Path,
    required=True,
    help="Directory containing Penglai sPMP Buildroot outputs",
)
parser.add_argument(
    "--cpu",
    choices=["minor", "atomic"],
    default="minor",
    help="CPU model: 'atomic' for boot checkpointing, 'minor' for evaluation",
)
parser.add_argument(
    "--save-checkpoint",
    type=Path,
    default=None,
    help="Directory where m5 checkpoint should serialize state and exit",
)
parser.add_argument(
    "--checkpoint",
    type=Path,
    default=None,
    help="Boot checkpoint directory to restore from",
)
parser.add_argument(
    "--readfile",
    type=Path,
    default=None,
    help="Optional host script exposed to guest via m5 readfile",
)
args = parser.parse_args()

buildroot_dir = args.buildroot_dir.resolve()
images_dir = buildroot_dir / "images"
build_dir = buildroot_dir / "build"
firmware_path = images_dir / "fw_jump.elf"
kernel_path = build_dir / "linux-custom" / "vmlinux"
rootfs_path = images_dir / "rootfs.ext2"
for path in (firmware_path, kernel_path, rootfs_path):
    if not path.is_file():
        parser.error(f"Missing boot artifact: {path}")

baseline_board_path = (
    Path(__file__).resolve().parents[2] / "gem5-baseline/baseline-board.py"
)
BaselineBoard = run_path(str(baseline_board_path))["BaselineBoard"]


def save_checkpoint_and_exit(ckpt_dir: Path):
    """Serialize simulation state to ckpt_dir and terminate Simulator.run."""
    ckpt_dir.mkdir(parents=True, exist_ok=True)
    m5.checkpoint(str(ckpt_dir))
    yield True


board = BaselineBoard(cpu_type=args.cpu)
board.set_kernel_disk_workload(
    kernel=KernelResource(local_path=str(kernel_path)),
    disk_image=DiskImageResource(
        local_path=str(rootfs_path),
        root_partition=None,
    ),
    bootloader=BootloaderResource(local_path=str(firmware_path)),
    kernel_args=["console=ttyS0", "root=/dev/vda", "rw", "gem5_ckpt=1"],
    readfile=str(args.readfile.resolve()) if args.readfile else None,
    checkpoint=args.checkpoint.resolve() if args.checkpoint else None,
)

exit_handlers = {}
if args.save_checkpoint is not None:
    exit_handlers[ExitEvent.CHECKPOINT] = save_checkpoint_and_exit(
        args.save_checkpoint.resolve()
    )

Simulator(board=board, on_exit_event=exit_handlers).run()
