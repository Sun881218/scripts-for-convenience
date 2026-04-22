import os
import zipfile
from pathlib import Path

def zip_all_folders():
    """
    压缩当前目录下所有 一级文件夹 为 同名zip文件
    每个文件夹 → 单独一个同名zip
    """
    # 当前工作目录
    current_dir = Path.cwd()
    print(f"📂 当前目录：{current_dir}")
    print("-" * 60)

    # 遍历当前目录下所有 一级项目
    for item in current_dir.iterdir():
        # 只处理 文件夹（跳过文件）
        if item.is_dir():
            folder_name = item.name          # 文件夹名
            zip_file_name = f"{folder_name}.zip"  # 压缩包名
            zip_path = current_dir / zip_file_name

            print(f"🗂️  正在压缩：{folder_name}")
            print(f"📦 生成压缩包：{zip_file_name}")

            try:
                # 开始压缩（递归压缩所有子文件/子文件夹）
                with zipfile.ZipFile(zip_path, 'w', zipfile.ZIP_DEFLATED) as zipf:
                    # 遍历文件夹内所有文件
                    for file_path in item.rglob('*'):
                        # 只压缩文件，跳过空目录
                        if file_path.is_file():
                            # 保留相对路径，避免压缩包内全是绝对路径
                            arcname = file_path.relative_to(item)
                            zipf.write(file_path, arcname)

                print(f"✅ 压缩完成：{zip_file_name}")
            except Exception as e:
                print(f"❌ 压缩失败：{str(e)}")
            print("-" * 60)

    print("\n🎉 所有文件夹压缩完成！")

if __name__ == "__main__":
    zip_all_folders()