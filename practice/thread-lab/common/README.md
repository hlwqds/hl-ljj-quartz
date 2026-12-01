# thread-lab 共享固件组件

套件内各工程共用的固件代码，一个组件一个目录。工程通过组件清单（`main/idf_component.yml`）用相对路径引用：

```yaml
dependencies:
  lab_ot_tap:
    path: ../../common/lab_ot_tap
```

## 组件

| 目录          | 作用                                                                                                                                                                             |
| ------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `lab_ot_tap/` | 把 OpenThread MAC 层收发的每一帧经控制台串口导出成 `OT-TAP` 行，由 `sniff/tools/ot_tap.py` 转成 pcapng。默认关闭，`idf.py menuconfig` 里打开「Thread lab: 802.15.4 frame tap」。 |

两个工程都开了 `MINIMAL_BUILD`，`main` 不显式声明依赖时只链接组件管理器解析出的依赖闭包。所以新组件要写在清单里，写进 `EXTRA_COMPONENT_DIRS` 或 `PRIV_REQUIRES` 都不能让它进入 `main` 的头文件搜索路径。
