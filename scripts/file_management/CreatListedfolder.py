import os
from pathlib import Path

def create_folders():
    """
    在当前目录下创建指定的所有文件夹
    包含容错处理：文件夹已存在时跳过，不报错
    """
    # 定义需要创建的文件夹名称列表（与图片中一致）

    # folder_names = [

        # "E11",
        # "E12",
        # "E13_10_RC01_CN_HIL_01",
        # "E14_10_RC01_CN_HIL_01",
        # "E14_10_RC02_CN_HIL_01",
        # "E14_11_RC01_CN_HIL_01",
        # "E15_10_RC01_CN_HIL_01",
        # "E16_10_RC01_CN_HIL_01",
        # "E17_10_RC01_CN_HIL_01"
    # ]
    folder_names = [
        "E11_10_RC02_CN_HIL_01",
        "E11_10_RC03_CN_HIL_01",
        "E11_10_RC04_CN_HIL_01",
        "E11_10_RC05_CN_HIL_01",
        "E11_10_RC06_CN_HIL_01",
        "E11_11_RC01_CN_HIL_01",
        "E11_11_RC02_CN_HIL_01",
        "E11_11_RC03_CN_HIL_01"
    ]
    # folder_names = [
        # "E12_10_RC01_CN_HIL_01",
        # "E12_11_RC01_CN_HIL_01",
        # "E12_11_RC02_CN_HIL_01"
    # ]


    # 获取当前工作目录（脚本运行的目录）
    current_dir = Path.cwd()
    print(f"📂 开始创建文件夹，当前目录：{current_dir}")
    print("-" * 50)

    # 遍历文件夹列表，逐个创建
    for folder_name in folder_names:
        folder_path = current_dir / folder_name
        try:
            # 创建文件夹，exist_ok=True 表示已存在则不报错
            folder_path.mkdir(exist_ok=True)
            print(f"✅ 成功创建/已存在：{folder_name}")
        except Exception as e:
            print(f"❌ 创建失败 {folder_name}：{str(e)}")

    print("-" * 50)
    print("🎉 所有文件夹处理完成！")

if __name__ == "__main__":
    create_folders()