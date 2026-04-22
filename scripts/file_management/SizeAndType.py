import os
from pathlib import Path

def get_folder_size(folder_path):
    """
    递归计算文件夹的总大小（字节）
    :param folder_path: 文件夹路径（Path对象/字符串）
    :return: 文件夹总字节数
    """
    total_size = 0
    folder_path = Path(folder_path)
    if not folder_path.is_dir():
        return total_size
    
    # 递归遍历文件夹内所有文件
    for item in folder_path.rglob("*"):
        if item.is_file():  # 只统计文件，跳过文件夹
            try:
                total_size += item.stat().st_size
            except Exception as e:
                print(f"⚠️  无法读取文件 {item} 大小: {str(e)}")
    return total_size

def convert_size(size_bytes):
    """
    将字节数转换为易读的单位（B/KB/MB/GB）
    :param size_bytes: 字节数
    :return: 格式化的大小字符串
    """
    if size_bytes == 0:
        return "0 B"
    # 单位换算（1024进制）
    size_units = ["B", "KB", "MB", "GB", "TB"]
    i = 0
    while size_bytes >= 1024 and i < len(size_units) - 1:
        size_bytes /= 1024
        i += 1
    return f"{size_bytes:.2f} {size_units[i]}"

def get_first_level_items_size():
    """
    获取当前目录下所有一级文件/文件夹的大小，并打印结果
    """
    current_dir = Path.cwd()
    print(f"📂 当前目录: {current_dir}\n")
    print(f"{'类型':<8} {'名称':<40} {'字节数':<15} {'易读大小'}")
    print("-" * 80)

    # 遍历当前目录下的所有一级子项
    for item in current_dir.iterdir():
        item_name = item.name
        item_path = item
        
        # 区分文件和文件夹
        if item_path.is_file():
            item_type = "文件"
            size_bytes = item_path.stat().st_size  # 获取文件字节大小
        elif item_path.is_dir():
            item_type = "文件夹"
            size_bytes = get_folder_size(item_path)  # 递归计算文件夹大小
        else:
            item_type = "其他"
            size_bytes = 0
        
        # 格式化输出
        size_readable = convert_size(size_bytes)
        print(f"{item_type:<8} {item_name:<40} {size_bytes:<15} {size_readable}")

    print("\n✅ 统计完成！")

if __name__ == "__main__":
    get_first_level_items_size()