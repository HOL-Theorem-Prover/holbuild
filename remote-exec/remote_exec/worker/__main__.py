import sys

from .cli import main


if __name__ == "__main__":
    if sys.version_info < (3, 14):
        # Older argparse versions use the script basename in help and errors.
        sys.argv[0] = "worker.py"
    main()
