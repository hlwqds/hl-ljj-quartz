# thread-lab 共享固件代码

套件内各工程共用的固件代码，一个组件一个目录。工程通过组件清单（`main/idf_component.yml`）用相对路径引用：

```yaml
dependencies:
  lab_ot_node:
    path: ../../common/lab_ot_node
```

## 组件

| 目录              | 作用                                                                                                                                                                                                                                                      |
| ----------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `lab_ot_tap/`     | 把 OpenThread MAC 层收发的每一帧经控制台串口导出成 `OT-TAP` 行，并在每次发送尝试结束时记一行结果（OK / NOACK / CCA / ABORT），由 `sniff/tools/ot_tap.py` 转成 pcapng 并统计重传。默认关闭，`idf.py menuconfig` 里打开「Thread lab: 802.15.4 frame tap」。 |
| `lab_ot_node/`    | Thread 节点的公共部分：开机用固定 dataset 自动入网、扩展地址取出厂 EUI-64、打印角色和地址，再启动上面两个组件。节点工程（`c6-node`、`s31-node`）的 `main` 只剩板级初始化。                                                                                |
| `lab_ot_traffic/` | `lab send` 控制台命令：把**一个**UDP 报文（默认 32 KB）交给协议栈，应用层不分块，接收端校验 CRC32 后回 ACK。                                                                                                                                              |

两个节点工程都开了 `MINIMAL_BUILD`，`main` 不显式声明依赖时只链接组件管理器解析出的依赖闭包。所以新组件要写在清单里，写进 `EXTRA_COMPONENT_DIRS` 或 `PRIV_REQUIRES` 都不能让它进入 `main` 的头文件搜索路径。

## 编译配置片段

`cmake/ipv6_fragmentation.cmake` 在 `project()` 之前 `include()`，为整个工程补上 OpenThread 的几项编译开关：打开 IPv6 分片、调大重组缓冲和发送队列上限。默认配置下一个大于约 11 KB 的 UDP 报文发不出去（发送队列只留 100 帧），细节和取值写在片段里。只给需要跑 `lab send` 大报文的工程用，路由器转发分片不依赖它。
