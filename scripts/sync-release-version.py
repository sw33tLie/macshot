"""Keep local builds aligned with the binaries published in the Sparkle feeds."""
from pathlib import Path
import re
import sys


def updated_project(project, version, build):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(-beta\.[0-9]+)?", version):
        raise ValueError("Invalid release version")
    if not re.fullmatch(r"[1-9][0-9]*", build):
        raise ValueError("Invalid Sparkle build number")

    # Only the app and its OCR service share these release settings.
    targets = {'$(MACSHOT_BUNDLE_ID)': 0, '$(MACSHOT_BUNDLE_ID).ocr': 0}

    def update(match):
        block = match.group()
        identifier = re.search(r'PRODUCT_BUNDLE_IDENTIFIER = "([^"]+)";', block)
        if not identifier or identifier[1] not in targets:
            return block
        targets[identifier[1]] += 1
        current = re.search(r'CURRENT_PROJECT_VERSION = ([0-9]+);', block)
        if not current or int(current[1]) > int(build):
            raise ValueError("Cannot verify a non-decreasing Sparkle build number")
        for key, value in [('CURRENT_PROJECT_VERSION', build), ('MARKETING_VERSION', version)]:
            block, count = re.subn(rf'(?m)^(\s*{key} = )[^;]+;', rf'\g<1>{value};', block)
            if count != 1:
                raise ValueError(f"Expected one {key} for {identifier[1]}")
        return block

    result = re.sub(r'(?ms)^\t\t\tbuildSettings = \{.*?^\t\t\t\};', update, project)
    if set(targets.values()) != {2}:
        raise ValueError(f"Expected Debug and Release settings for both targets, got {targets}")
    return result


if __name__ == '__main__':
    path = Path(__file__).resolve().parents[1] / 'macshot.xcodeproj/project.pbxproj'
    path.write_text(updated_project(path.read_text(), *sys.argv[1:]))
