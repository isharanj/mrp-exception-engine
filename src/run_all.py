"""
Runs the whole project end to end: generate -> pipeline -> evaluate.

Run:  python src/run_all.py
"""
from __future__ import annotations

import generate_data
import run_pipeline
import evaluate


def main() -> None:
    banner = "=" * 78
    print(f"\n{banner}\nSTEP 1/3  generating synthetic ERP data with planted defects\n{banner}")
    generate_data.main()

    print(f"\n{banner}\nSTEP 2/3  bronze -> silver -> gold\n{banner}")
    run_pipeline.main()

    print(f"\n{banner}\nSTEP 3/3  scoring the engine against ground truth\n{banner}")
    evaluate.main()


if __name__ == "__main__":
    main()
