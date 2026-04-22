import os

BASE_DIR = "scripts-for-convenience"

STRUCTURE = {
    "": [
        "README.md",
        "requirements.txt",
        ".gitignore",
        "LICENSE"
    ],
    "core": [
        "__init__.py",
        "config.py",
        "utils.py"
    ],
    "scripts": {
        "file_management": [
            "batch_rename.py",
            "organize_downloads.py"
        ],
        "system_utils": [
            "break_reminder.py",
            "scheduled_shutdown.py"
        ],
        "network": [
            "check_website_status.py",
            "weather_report.py"
        ],
        "office_tools": [
            "merge_csv.py"
        ]
    },
    "configs": [
        "settings.json"
    ],
    "logs": [
        "app.log"
    ],
    "docs": [
        "usage.md"
    ]
}

def create_structure(base, structure):
    for parent, children in structure.items():
        parent_path = os.path.join(base, parent) if parent else base
        os.makedirs(parent_path, exist_ok=True)

        if isinstance(children, dict):
            for subdir, files in children.items():
                sub_path = os.path.join(parent_path, subdir)
                os.makedirs(sub_path, exist_ok=True)
                for file in files:
                    open(os.path.join(sub_path, file), "w").close()

        elif isinstance(children, list):
            for item in children:
                open(os.path.join(parent_path, item), "w").close()

create_structure(BASE_DIR, STRUCTURE)

print("✅ Repository structure created correctly.")