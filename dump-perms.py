# /// script
# requires-python = ">=3.14"
# dependencies = [
#   "ext4>=1.4.1",
# ]
# ///

"""Dump Owner, Mode and SELinux info from ext4 image."""

from sys import stderr
from stat import S_IMODE
from argparse import ArgumentParser
from logging import getLogger
from logging import StreamHandler
from pathlib import Path
from ext4 import Volume


class ParsedArgs:
    directory: Path
    image: Path
    format_str: str
    ignore_depth: int

    def __init__(self):
        self.__logger = getLogger(__name__)
        self.__logger.setLevel("INFO")
        self.__logger.addHandler(StreamHandler(stderr))
        for handler in self.__logger.handlers:
            handler.setLevel(self.__logger.level)

    def run(self) -> None:
        with self.image.open("rb") as reader:
            volume = Volume(reader)
            for path in self.directory.glob("**"):
                rpath = path.relative_to(self.directory.parent)
                if len(rpath.parents) > self.ignore_depth:
                    self.__logger.debug("Checking %s...", rpath)
                    inode = volume.inode_at(str("/" / rpath))
                    selinux = ""
                    for key, value in inode.xattrs:
                        if key == "security.selinux":
                            selinux = value.decode().rstrip("\0")
                            break
                    print(
                        self.format_str.format(
                            path=rpath,
                            uid=inode.i_uid,
                            gid=inode.i_gid,
                            mode=oct(S_IMODE(inode.i_mode)).lstrip("0o"),
                            selinux=selinux,
                        )
                    )


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument(
        "--directory",
        help="Existing directory contains files to dump.",
        type=Path,
        required=True,
    )
    parser.add_argument(
        "--image",
        help="The ext4 filesystem image to dump.",
        type=Path,
        required=True,
    )
    parser.add_argument(
        "--format-str",
        help="The string to control formatting of the dumped information.",
        required=True,
    )
    parser.add_argument(
        "--ignore-depth",
        help="The path in image that depth lesses than or equals to this value is ignored.",
        type=int,
        default=0,
    )
    args = parser.parse_args(namespace=ParsedArgs())
    args.run()
