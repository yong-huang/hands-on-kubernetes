== Summary vs Histogram 对照结论（实验 07） ==
1. Python prometheus_client 的 Summary 只输出 _count/_sum（无 quantile 序列，
   构造函数不存在 quantiles 参数——与 Go 客户端不同，实测 TypeError 验证）。
2. 因此 Summary 在本栈里只能回答"调用了多少次、平均多久"（sum/count），
   分位数问题（P95/P99）只能靠 Histogram 的桶 + histogram_quantile。
3. Histogram 桶是服务端预先划定的，跨实例可聚合（sum 各桶再算分位数）；
   Summary 的分位数若存在则不可跨实例聚合——这是选型的决定性差异。
4. 实测数据：Summary _count = 3（含支付成功/失败两路）。
5. 何时仍选 Summary：只要"总次数与总耗时"、不需要分位数且不跨实例
   聚合时，Summary 的 _count/_sum 开销比 Histogram 的多桶略低。