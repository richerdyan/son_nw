function make_low_rate_report
import mlreportgen.dom.*
outDir = fileparts(mfilename('fullpath'));
load(fullfile(outDir,'simulation_results.mat'),'results','summary');

los = summary(summary.Scenario == "los_awgn",:);
k10 = summary(summary.Scenario == "rician_k10",:);
k0 = summary(summary.Scenario == "rician_k0",:);
fast = summary(summary.Scenario == "rician_k0_fast",:);

makeDocument('docx',outDir,results,summary,los,k10,k0,fast);
makeDocument('pdf',outDir,results,summary,los,k10,k0,fast);
end

function makeDocument(type,outDir,results,summary,los,k10,k0,fast)
import mlreportgen.dom.*
baseName = '无人机视距信道_单符号超低码率LDPC与10符号Chase_仿真对比报告_补充30km多普勒分析';
doc = Document(fullfile(outDir,[baseName '.' type]),type);
pageLayout = doc.CurrentPageLayout;
pageLayout.PageSize.Width = '8.27in';
pageLayout.PageSize.Height = '11.69in';
pageLayout.LeftMargin = '0.72in';
pageLayout.RightMargin = '0.72in';
pageLayout.TopMargin = '0.68in';
pageLayout.BottomMargin = '0.68in';

addTitle(doc,'无人机视距信道下单符号超低码率 LDPC 与 10 符号 LLR Chase 合并方案对比报告');
addCentered(doc,'5G NR LDPC · 净码率 1/10 · 单 OFDM 符号译码 · Rician + AWGN + NBI',12,true);
addCentered(doc,'载频 2.5 GHz · 无人机速度 30 km/h · 报告日期 2026-12-16',10,false);
addParagraph(doc,sprintf(['摘要：本报告在原“1 个 OFDM 符号与 10 个符号 LLR Chase 合并”报告基础上，提出单符号超低码率替代方案。' ...
    '发射端将 120 bit 净荷经 CRC16、5G NR BG2 LDPC、速率匹配和频域交织后，映射到一个 OFDM 符号的 600 个 QPSK 子载波；' ...
    '接收端只用一个符号的软信息完成 LDPC 译码。原 10 符号 Chase 与新方案的净有效码率均为 1/10，因此可按每信息比特能量公平比较。' ...
    '仿真显示：纯 LoS 下达到 BER=10^{-3} 时，新方案所需 Es/N0 为 %.2f dB，原 Chase 为 %.2f dB，编码增益 %.2f dB；' ...
    'K=10 dB 时增益为 %.2f dB；K=0 dB 低多普勒时增益为 %.2f dB，负值表示单符号方案在深衰落中需要更高 SNR。' ...
    '新方案把数据接收窗口从 10 个数据符号缩短为 1 个，并利用结构化编码和频域交织提高抗局部干扰能力。'], ...
    los.LDPC_EsN0_dB,los.Chase_EsN0_dB,los.LDPC_Gain_EsN0_dB,k10.LDPC_Gain_EsN0_dB,k0.LDPC_Gain_EsN0_dB));
addHeading(doc,'核心结论',1);
addBullet(doc,'单符号 LDPC 的收益来自信道编码，不依赖跨符号能量累积；每符号 Es/N0 与每信息比特 Eb/N0 两种口径下具有相同增益。');
addBullet(doc,'最低时延模式每个 10 ms 周期发送一个 120 bit 码块，净速率为 12 kbps；若 10 个数据符号各发送一个独立码块，则恢复 120 kbps，且仍不需要 Chase 合并。');
addBullet(doc,sprintf('K=0 dB 深衰落下，新方案缺少时间分集：低多普勒增益为 %.2f dB，高多普勒增益为 %.2f dB；此类场景仍应保留时间分集作为可选增强手段。',k0.LDPC_Gain_EsN0_dB,fast.LDPC_Gain_EsN0_dB));
addBullet(doc,'原方案译码复杂度低，新方案存储和等待时间更小但需要 LDPC 迭代译码。工程选型应同时考虑目标 BER、净速率、时延和基带算力。');
append(doc,PageBreak());

addHeading(doc,'1 原报告结论与本方案目标',1);
addHeading(doc,'1.1 原报告的关键结论',2);
addParagraph(doc,'原报告采用 LTE 类 14 符号/1 ms 子帧，其中 4 个整符号导频、10 个数据符号；QPSK 未编码数据在 10 个数据符号上重复，接收端逐符号计算 LLR 后求和。信道为 Rician 小尺度衰落加 AWGN，低多普勒 fd=69.44 Hz，高多普勒参考 fd=1000 Hz。');
addBullet(doc,'纯 LoS 下，10 符号 Chase 相对单符号约 10 dB 的增益来自 10 倍总能量；按每信息比特 Eb/N0 归一化后，这部分增益消失。');
addBullet(doc,'低多普勒时 10 次重复的信道高度相关，额外时间分集有限；高多普勒时信道去相关，时间分集贡献显著增加。');
addBullet(doc,'噪声型窄带干扰造成误码平层。时间 Chase 能利用符号间独立的干扰噪声，但对持续相干单音不能提供同等收益。');
addHeading(doc,'1.2 替代思路',2);
addParagraph(doc,'把原方案的“时间重复码”替换为“结构化低密度奇偶校验码”：所有校验冗余都放入同一个 OFDM 符号，通过 LDPC 的校验约束恢复低信噪比下的信息，而不是等待 10 个符号后累加同一数据的 LLR。频域交织把受窄带干扰影响的相邻编码位分散到整个码块，再由 LDPC 译码器利用全校验关系修复。');
addParagraph(doc,'该替代方案的直接目标是缩短接收窗口、降低软信息缓存、改善编码增益和抗局部子载波干扰能力；若需要保持原子帧净速率，则在其余数据符号发送彼此独立的新码块。');

addHeading(doc,'2 单符号超低码率 NR-LDPC 方案',1);
addHeading(doc,'2.1 发射与接收流程',2);
addParagraph(doc,'发射链路：120 bit 净荷 → CRC16 附加 → BG2 码块分段与填充 → NR-LDPC 编码 → RV=0 速率匹配 → 1200 bit 频域随机交织 → 600 子载波 QPSK → 单个 OFDM 符号。');
addParagraph(doc,'接收链路：FFT → 信道均衡 → QPSK max-log LLR → 频域解交织 → LDPC 速率恢复 → 50 次上限的分层置信传播译码 → 码块解分段 → CRC16 校验。译码在一个 OFDM 符号接收完成后开始。');
addHeading(doc,'2.2 码字与资源参数',2);
addTable(doc,{'参数','取值','说明'},{
    '净荷 / CRC','120 bit / CRC16','CRC 用于块校验，不计入净荷'
    '基图与提升因子','BG2，Z = 24','标准 NR 码块分段自动确定'
    '分段后码块','240 bit','136 bit 数据与 CRC，加 104 bit 填充'
    '基础码字 / 速率匹配输出','1200 bit / 1200 bit','无需多符号重复'
    '调制与资源','QPSK，600 子载波','占 1 个数据 OFDM 符号'
    '净码率','120/1200 = 1/10','包含 CRC 开销后的净信息码率'
    '接收算法','max-log LLR + 分层 BP','最大 50 次迭代，CRC 校验'});
addHeading(doc,'2.3 软判决与窄带干扰处理',2);
addParagraph(doc,'第 k 个均衡后 QPSK 符号 z(k) 的两个 max-log LLR 写为 L1(k)=2√2·Re{z(k)}/σ²(k)，L2(k)=2√2·Im{z(k)}/σ²(k)。σ²(k) 同时包含 AWGN 和窄带干扰方差；衰落信道下使用均衡后的等效噪声方差。交织仅改变编码位到子载波的映射，不改变总发射能量。');
addParagraph(doc,'对于噪声型 NBI，接收机将受干扰子载波的低可靠软信息送入 LDPC 译码器。低码率校验冗余和频域交织共同降低局部坏子载波对整个码块的影响。持续相干单音场景仍应结合子载波擦除或干扰估计。');

addHeading(doc,'3 公平比较口径与速率',1);
addHeading(doc,'3.1 有效码率和 Eb/N0',2);
addParagraph(doc,'原 Chase 每帧发送 1200 bit 净荷，使用 10×1200 个 QPSK 信道比特，因此有效码率 Reff=1200/(10×1200)=1/10。新方案每个码块发送 120 bit 净荷，使用 1200 个信道比特，Reff=120/1200=1/10。两者均为 QPSK，故统一有 Eb/N0=Es/[2Reff·N0]，换算为 dB 时 Eb/N0=Es/N0+6.99 dB。');
addParagraph(doc,'原 Chase 的单帧总能量和净荷均为新单码块的 10 倍，但二者每信息比特数据能量相同。新方案在相同 Es/N0 下的门限改善可直接解释为结构化信道编码收益。上述 Eb/N0 沿用原报告口径，不含 4 个整符号导频；单码块低时延模式的导频开销需在完整链路预算中单独计算。');
addHeading(doc,'3.2 净速率和发送时长',2);
addTable(doc,{'模式','每 10 ms 净荷','占用数据符号','平均净速率','译码方式'},{
    '原 10 符号 Chase','1200 bit','10 个重复符号','120 kbps','10 个符号 LLR 求和'
    '新方案：单码块低时延','120 bit','1 个符号','12 kbps','单符号 LDPC 译码'
    '新方案：独立块占满子帧','10×120 bit','10 个独立符号','120 kbps','每符号独立 LDPC 译码'});
addParagraph(doc,'独立块占满子帧模式与原 Chase 具有相同净速率和相同总发送能量；其平均 BER 与单码块曲线一致，但慢衰落中不同码块的错误事件可能相关。最低时延模式只占用一个数据符号，其余时间可用于休眠或调度其他业务。');

addHeading(doc,'4 仿真设置与验证方法',1);
addTable(doc,{'项目','设置'},{
    '信道','Rician K=0/10 dB、纯 LoS；Jakes/Clarke 时间相关'
    '频域等效模型','每个 OFDM 符号一个平坦 Rician 系数，忽略符号内 ICI，与原报告一致'
    '多普勒','fd=69.44 Hz；快变参考 fd=1000 Hz'
    'OFDM 数据资源','600 QPSK 子载波/符号'
    'SNR 定义','Es 为每个 QPSK 子载波符号的平均能量，不含导频'
    '信道估计','理想 CSI'
    'NBI','600 子载波中 19 个受扰，SIR=0 dB；符号间独立复高斯干扰'
    '新方案译码','NR BG2 LDPC，分层 BP，最大 50 次迭代'
    '停止规则','每点目标 1000 个比特错误；Chase/LDPC 最多 2000/3000 帧'
    '零误码绘图','以 0.5/累计比特数作为绘图上限'
    '门限提取','对相邻仿真的 log10(BER) 线性插值到 BER=10^{-3}'});
addParagraph(doc,'新仿真接收机采用理想 CSI，因此结果反映调制、合并与译码本身。原报告中的导频 MMSE 损耗可在后续按相同导频结构叠加。原 Chase 在无 NBI 场景与原报告门限进行交叉核验，以检查信道、噪声和 LLR 口径。');
append(doc,PageBreak());

addHeading(doc,'5 仿真结果',1);
addHeading(doc,'5.1 BER 曲线',2);
addImage(doc,fullfile(outDir,'ber_comparison.png'),'6.75in');
addParagraph(doc,'图 1 两种方案的 BER 对比。横轴为每个 QPSK 子载波符号的 Es/N0；两种方案的 Eb/N0 曲线整体右移 6.99 dB，曲线间增益不变。曲线保留原始 Monte Carlo 点，不作单调平滑；高 SNR 零误码点按累计样本数给出绘图上限。');

addHeading(doc,'5.2 BER=10^{-3} 门限与编码增益',2);
headers = {'场景','Chase Es/N0','LDPC Es/N0','增益','Chase Eb/N0','LDPC Eb/N0'};
rows = cell(height(summary),6);
for i = 1:height(summary)
    rows(i,:) = {char(summary.ScenarioTitle(i)),num(summary.Chase_EsN0_dB(i)),num(summary.LDPC_EsN0_dB(i)), ...
        num(summary.LDPC_Gain_EsN0_dB(i)),num(summary.Chase_EbN0_dB(i)),num(summary.LDPC_EbN0_dB(i))};
end
addTable(doc,headers,rows);
addParagraph(doc,'表 4 中所有 SNR 单位均为 dB，“增益”=Chase 门限−LDPC 门限，正值表示新方案需要更低的 SNR。NBI 场景若高 SNR 端存在平层，门限仅描述首次跨越 10^{-3} 的位置。');
addImage(doc,fullfile(outDir,'required_snr_comparison.png'),'6.55in');
addParagraph(doc,sprintf(['纯 LoS 下新方案相对原 Chase 的编码增益为 %.2f dB。K=10 dB 时为 %.2f dB，K=0 dB 低多普勒时为 %.2f dB。' ...
    '在 K=0 dB、fd=1000 Hz 时，Chase 通过时间去相关获得更多分集，新方案相对增益为 %.2f dB。' ...
    '因此，新方案的门限优势出现在纯 LoS 和 K=10 dB 链路；K=0 dB 深衰落下，单符号方案缺少时间分集，原 Chase 更可靠。'], ...
    los.LDPC_Gain_EsN0_dB,k10.LDPC_Gain_EsN0_dB,k0.LDPC_Gain_EsN0_dB,fast.LDPC_Gain_EsN0_dB));
addParagraph(doc,'对于单符号 LDPC，fd 只改变符号间相关性，不改变单个符号的一阶衰落分布，因此 K=0 dB 下慢/快多普勒门限理论上相同，表中差异来自有限样本波动。Chase 使用 10 个符号，fd 增大会直接去相关并提高时间分集，所以其慢/快多普勒门限存在实质差异。');

addHeading(doc,'5.3 30 km/h 实际工况下的多普勒与时间分集影响',2);
addHeading(doc,'5.3.1 信道变化速度',3);
addParagraph(doc,'在载频 2.5 GHz、无人机速度 30 km/h 时，fd=v·fc/c=69.44 Hz，相干时间约为 6.1 ms，大于整个 1 ms 激活子帧。10 个数据符号首尾跨度约 0.93 ms，其散射信道相关系数约为 J0(2π·69.44·0.00093)≈0.96，说明 10 次重复经历的小尺度信道仍高度相关。');
addTable(doc,{'指标','30 km/h 时的数值','对方案的影响'},{
    '最大多普勒频移','69.44 Hz','对应相干时间约 6.1 ms'
    '10 个数据符号首尾相关系数','约 0.96','Chase 的时间去相关程度有限'
    '单 OFDM 符号内相位变化','约 1.8°','单符号 LDPC 受符号内多普勒影响很小'
    'fd / 15 kHz 子载波间隔','约 0.0046','与原报告一致，可忽略符号内 ICI'});
addHeading(doc,'5.3.2 扣除 10 dB 能量后的时间分集收益',3);
addParagraph(doc,'原报告中，10 符号 Chase 相对单符号包含约 10 dB 的重复能量增益。扣除这部分后，30 km/h 下由时间去相关带来的额外收益如下。该表引用原报告的理想 CSI 门限分解，用于区分能量累积与时间分集。');
addTable(doc,{'信道','30 km/h 时额外时间分集收益','解释'},{
    '纯 LoS','约 0 dB','信道不变，只有重复能量收益'
    'Rician K=10 dB','约 0.15 dB','强 LoS 下时间分集几乎可忽略'
    'Rician K=0 dB','约 2.07 dB','深衰落中存在一定时间去相关收益'
    'Rayleigh 极限','约 3.58 dB','无 LoS 时收益相对较大'});
addHeading(doc,'5.3.3 对两种方案门限差的定量影响',3);
addTable(doc,{'场景','Chase 门限','LDPC 门限','LDPC 增益'},{
    '纯 LoS，69.44 Hz',num(los.Chase_EsN0_dB),num(los.LDPC_EsN0_dB),num(los.LDPC_Gain_EsN0_dB)
    'K=10 dB，69.44 Hz',num(k10.Chase_EsN0_dB),num(k10.LDPC_EsN0_dB),num(k10.LDPC_Gain_EsN0_dB)
    'K=0 dB，69.44 Hz',num(k0.Chase_EsN0_dB),num(k0.LDPC_EsN0_dB),num(k0.LDPC_Gain_EsN0_dB)
    'K=0 dB，1000 Hz',num(fast.Chase_EsN0_dB),num(fast.LDPC_EsN0_dB),num(fast.LDPC_Gain_EsN0_dB)});
addParagraph(doc,sprintf(['表中门限单位均为 dB，增益仍为 Chase 门限减去 LDPC 门限。K=0 dB 下，新方案自身在 30 km/h 和 1000 Hz 时的门限分别为 %.2f dB 和 %.2f dB，' ...
    '仅相差 %.2f dB，属于有限样本波动；理论上，单符号方案对符号间多普勒相关性不敏感。' ...
    '同期 Chase 门限从 %.2f dB 改善到 %.2f dB，获得 %.2f dB 的额外改善。因此 fast fading 下两方案差距拉大的主要原因是 Chase 时间分集增强，而非单符号 LDPC 自身显著恶化。'], ...
    k0.LDPC_EsN0_dB,fast.LDPC_EsN0_dB,fast.LDPC_EsN0_dB-k0.LDPC_EsN0_dB, ...
    k0.Chase_EsN0_dB,fast.Chase_EsN0_dB,k0.Chase_EsN0_dB-fast.Chase_EsN0_dB));
addParagraph(doc,'工程结论：30 km/h 强 LoS 条件下，时间分集通常只有约 0～0.2 dB，新方案仍保持门限和低时延优势；只有在低 K 深衰落场景，才需要重点考虑 Chase 的时间分集价值。1000 Hz 是快变信道参考，不应直接当作 30 km/h 无人机链路的性能损耗。');

addHeading(doc,'5.4 与原报告的 Chase 门限交叉核验',2);
validation = {
    '纯 LoS，69.44 Hz','-0.20',num(los.Chase_EsN0_dB)
    'K=10 dB，69.44 Hz','2.37',num(k10.Chase_EsN0_dB)
    'K=0 dB，69.44 Hz','13.50',num(k0.Chase_EsN0_dB)
    'K=0 dB，1000 Hz','3.09',num(fast.Chase_EsN0_dB)};
addTable(doc,{'场景','原报告 Chase 门限','本次复现 Chase 门限'},validation);
addParagraph(doc,'本次使用 600 子载波和独立 Monte Carlo 随机序列；门限差异来源包括有限样本、相关信道序列实现和插值方法，方案结论以本次统一实现内的直接对比为准。纯 LoS 理论基准为 Pb=Q[√(10·10^(Es/N0/10))]，对应 BER=10^{-3} 时 Es/N0 约为 -0.20 dB。');

addHeading(doc,'5.5 单符号 LDPC 的 BLER',2);
addImage(doc,fullfile(outDir,'ldpc_ber_bler.png'),'6.75in');
addParagraph(doc,'图 3 给出新方案 120 bit 码块的 BER 与 BLER。BLER 按 CRC 错误或净荷比特错误计数。原 Chase 的块长为 1200 bit，与新码块长度不同，因此两种方案的主要可靠性比较采用 BER，BLER 用于新方案的码块设计。');

addHeading(doc,'5.6 窄带干扰结果',2);
nbiRows = results(results.NBI & results.EsN0_dB == 20,:);
nbiTable = cell(height(nbiRows),4);
for i = 1:height(nbiRows)
    nbiTable(i,:) = {char(nbiRows.ScenarioTitle(i)),char(nbiRows.SchemeLabel(i)),num(nbiRows.BER(i)),num(nbiRows.BLER(i))};
end
addTable(doc,{'场景','方案','20 dB 时 BER','20 dB 时 BLER'},nbiTable);
addParagraph(doc,'NBI 结果应与无 NBI 曲线同时阅读： Chase 依靠符号间独立的干扰噪声获得软合并平均，新方案依靠码内校验和频域交织纠正局部低可靠位。若误码率在高 SNR 区不再明显下降，则表明当前码长、交织和干扰模型下出现残余平层。');

addHeading(doc,'6 工程复杂度与选型建议',1);
addTable(doc,{'维度','10 符号 Chase','单符号超低码率 LDPC'},{
    '主要增益来源','10 倍能量 + 可能的时间分集','结构化编码增益'
    '数据等待窗口','10 个数据符号','1 个数据符号'
    '软信息缓存','约 12000 个 LLR/1200 bit 净荷','1200 个 LLR/120 bit 净荷'
    '译码运算','LLR 求和与硬判决','LDPC 迭代、速率恢复与 CRC'
    '低多普勒 LoS','约 10 dB 能量合并，分集有限','编码增益明显，时延低'
    '高多普勒深衰落','时间去相关带来显著分集','单符号无时间分集'
    'NBI 机理','时间平均噪声型干扰','频域分散 + LDPC 纠正'
    '占满子帧的净速率','120 kbps','10 个独立码块时 120 kbps'});
addParagraph(doc,'推荐将单符号 R=1/10 NR-LDPC 作为低时延、强 LoS、慢变链路和局部窄带干扰场景的默认新 MCS。需要 120 kbps 时，在 10 个数据符号调度独立 LDPC 码块；需要最低接收功耗时，每 10 ms 只发送一个码块并进入休眠。对于高多普勒、低 K 因子且目标 BER 较低的场景，可保留原时间重复作为鲁棒模式。');

addHeading(doc,'7 结论与复现文件',1);
addParagraph(doc,sprintf(['本方案在保持净有效码率 1/10 的条件下，将时间域重复替换为单符号 NR-LDPC 编码。' ...
    '仿真得到其相对 10 符号 Chase 在纯 LoS、K=10 dB 和 K=0 dB 慢衰落下的 BER=10^{-3} 门限差分别为 %.2f、%.2f 和 %.2f dB，' ...
    '其中负值表示新方案门限更高。新方案同时把一个码块的数据接收窗口缩短到单个 OFDM 符号。深衰落下 Chase 的时间分集优势仍然明显，工程上应依据链路场景选择模式。'], ...
    los.LDPC_Gain_EsN0_dB,k10.LDPC_Gain_EsN0_dB,k0.LDPC_Gain_EsN0_dB));
addBullet(doc,'run_single_symbol_low_rate.m：完整发射、信道、接收、Monte Carlo 统计与绘图脚本。');
addBullet(doc,'simulation_results.csv：所有 SNR 点的 BER、BLER、错误数和累计样本数。');
addBullet(doc,'required_snr_ber_1e-3.csv：门限、Eb/N0 换算及增益汇总。');
addBullet(doc,'ber_comparison.png、required_snr_comparison.png、ldpc_ber_bler.png：报告原图。');
addParagraph(doc,'复现命令：在本目录运行 matlab -batch "run_single_symbol_low_rate(''full'');"。所需环境为 MATLAB R2026a、5G Toolbox 和 Communications Toolbox。');

close(doc);
end

function addTitle(doc,text)
import mlreportgen.dom.*
p = Paragraph(text);
p.Style = {FontFamily('Microsoft YaHei'),FontSize('22pt'),Bold(true),Color('#17365D'), ...
    HAlign('center')};
append(doc,p);
end

function addCentered(doc,text,size,bold)
import mlreportgen.dom.*
p = Paragraph(text);
p.Style = {FontFamily('Microsoft YaHei'),FontSize([num2str(size) 'pt']),Bold(bold), ...
    HAlign('center')};
append(doc,p);
end

function addHeading(doc,text,level)
import mlreportgen.dom.*
if level == 1
    h = Heading1(text);
elseif level == 2
    h = Heading2(text);
else
    h = Heading3(text);
end
h.Style = {FontFamily('Microsoft YaHei'),Color('#17365D')};
append(doc,h);
end

function addParagraph(doc,text)
import mlreportgen.dom.*
p = Paragraph(text);
p.Style = {FontFamily('Microsoft YaHei'),FontSize('10.5pt')};
append(doc,p);
end

function addBullet(doc,text)
import mlreportgen.dom.*
item = ListItem(text);
item.Style = {FontFamily('Microsoft YaHei'),FontSize('10.5pt')};
list = UnorderedList();
append(list,item);
append(doc,list);
end

function addTable(doc,headers,rows)
import mlreportgen.dom.*
table = Table();
table.Style = {Width('100%'),Border('single','black','0.5px'),ColSep('single','black','0.5px'), ...
    RowSep('single','black','0.5px')};
table.TableEntriesStyle = {FontFamily('Microsoft YaHei'),FontSize('8.5pt')};
row = TableRow();
for i = 1:numel(headers)
    entry = TableEntry(headers{i});
    entry.Style = {Bold(true),BackgroundColor('#D9EAF7')};
    append(row,entry);
end
append(table,row);
for r = 1:size(rows,1)
    row = TableRow();
    for c = 1:size(rows,2)
        append(row,TableEntry(rows{r,c}));
    end
    append(table,row);
end
append(doc,table);
append(doc,Paragraph(' '));
end

function addImage(doc,path,width)
import mlreportgen.dom.*
p = Paragraph();
p.Style = {HAlign('center')};
image = Image(path);
image.Width = width;
append(p,image);
append(doc,p);
end

function value = num(x)
value = sprintf('%.2f',x);
end
