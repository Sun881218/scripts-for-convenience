import os
import sys

def get_size(path):
    """
    计算文件或文件夹的总大小（字节）
    文件夹会递归统计所有内部文件
    """
    total = 0
    if os.path.isfile(path):
        # 如果是文件，直接返回大小
        return os.path.getsize(path)
    elif os.path.isdir(path):
        # 如果是文件夹，遍历所有文件累加大小
        for dir_path, _, filenames in os.walk(path):
            for f in filenames:
                fp = os.path.join(dir_path, f)
                # 跳过无法访问的文件
                try:
                    total += os.path.getsize(fp)
                except:
                    continue
    return total

def size_format(size_bytes):
    """
    把字节数自动格式化为 B / KB / MB / GB / TB
    """
    if size_bytes == 0:
        return "0 B"
    units = ["B", "KB", "MB", "GB", "TB"]
    i = 0
    while size_bytes >= 1024 and i < len(units) - 1:
        size_bytes /= 1024
        i += 1
    return f"{size_bytes:.2f} {units[i]}"

def main():
    # 获取当前脚本运行的目录
    current_dir = os.getcwd()
    print(f"📁 当前目录：{current_dir}")
    print("=" * 60)

    # 遍历当前目录下的所有一级项目（文件 + 文件夹）
    items = os.listdir(current_dir)
    for item in sorted(items):
        item_path = os.path.join(current_dir, item)
        try:
            total_bytes = get_size(item_path)
        except PermissionError:
            print(f"{item:<30}  无法访问")
            continue

        size_str = size_format(total_bytes)
        # 格式化输出，左对齐更美观
        print(f"{item:<30}  {size_str}")

    print("=" * 60)
    print("✅ 统计完成！")

if __name__ == "__main__":
    main()