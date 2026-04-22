import os
import zipfile
from pathlib import Path

def unzip_all_zip_files():
    """
    解压当前目录下的所有ZIP文件：
    1. 每个ZIP文件对应创建同名文件夹
    2. 解压内容到该文件夹，保持原始目录结构
    3. 跳过非ZIP文件，处理异常情况
    """
    # 获取当前工作目录
    current_dir = Path.cwd()
    print(f"📂 开始解压，当前目录：{current_dir}")
    print("-" * 60)

    # 遍历当前目录下的所有文件
    for item in current_dir.iterdir():
        # 仅处理文件，且后缀为.zip（不区分大小写）
        if item.is_file() and item.suffix.lower() == ".zip":
            zip_file_path = item
            zip_file_name = item.stem  # 去掉后缀的ZIP文件名（如test.zip -> test）
            # 解压目标文件夹：当前目录 + ZIP文件名（避免重名）
            extract_dir = current_dir / zip_file_name

            # 创建解压文件夹（已存在则跳过创建）
            extract_dir.mkdir(exist_ok=True)
            print(f"🔧 处理ZIP文件：{zip_file_path.name}")
            print(f"📁 解压到：{extract_dir}")

            try:
                # 打开ZIP文件并解压
                with zipfile.ZipFile(zip_file_path, 'r') as zipf:
                    # 检查ZIP文件是否损坏
                    if zipf.testzip() is not None:
                        print(f"❌ {zip_file_path.name} 是损坏的ZIP文件，跳过！")
                        continue
                    
                    # 解压所有内容（保持原始目录结构）
                    zipf.extractall(path=extract_dir)
                    print(f"✅ {zip_file_path.name} 解压完成！")
            except zipfile.BadZipFile:
                print(f"❌ {zip_file_path.name} 不是有效的ZIP文件，跳过！")
            except PermissionError:
                print(f"❌ 无权限解压 {zip_file_path.name}，请检查文件权限！")
            except Exception as e:
                print(f"❌ 解压 {zip_file_path.name} 失败：{str(e)}")
            print("-" * 60)

    print("\n🎉 所有ZIP文件处理完成！")

if __name__ == "__main__":
    unzip_all_zip_files()