function run_single_symbol_low_rate(mode)
if nargin < 1
    mode = 'full';
end
outDir = fileparts(mfilename('fullpath'));
if strcmpi(mode,'refresh')
    load(fullfile(outDir,'simulation_results.mat'),'results');
    summary = makeSummary(results);
    writetable(summary,fullfile(outDir,'required_snr_ber_1e-3.csv'));
    makePlots(results,summary,outDir);
    save(fullfile(outDir,'simulation_results.mat'),'summary','-append');
    return
end
nSc = 600;
nCoded = 2*nSc;
payload = 120;
codeRate = payload/nCoded;
symbolInterval = 1e-3/14;
rng(20261216);
frequencyInterleaver = randperm(nCoded).';

cases = struct( ...
    'key', {'los_awgn','rician_k10','rician_k0','rician_k0_fast','los_nbi','rician_k10_nbi'}, ...
    'title', {'Pure LoS / AWGN','Rician K = 10 dB','Rician K = 0 dB','Rician K = 0 dB, fast fading','Pure LoS + NBI','Rician K = 10 dB + NBI'}, ...
    'KdB', {Inf,10,0,0,Inf,10}, ...
    'fd', {69.44,69.44,69.44,1000,69.44,69.44}, ...
    'nbi', {false,false,false,false,true,true}, ...
    'snr', {-12:1:4,-12:1:10,-10:2:18,-12:2:20,-12:2:20,-12:2:20});

if strcmpi(mode,'smoke')
    cases = cases(2);
    cases.snr = -8:2:0;
    targetErrors = 40;
    maxFrames = struct('chase',80,'ldpc',150);
    zeroStop = struct('chase',80,'ldpc',150);
else
    targetErrors = 1000;
    maxFrames = struct('chase',2000,'ldpc',3000);
    zeroStop = struct('chase',500,'ldpc',1000);
end

results = table();
for caseIdx = 1:numel(cases)
    cfg = cases(caseIdx);
    channelFilter = makeChannelFilter(cfg.fd,symbolInterval);
    for schemeIdx = 1:2
        if schemeIdx == 1
            scheme = 'chase';
            schemeLabel = '10-symbol Chase, uncoded QPSK';
        else
            scheme = 'ldpc';
            schemeLabel = 'Single-symbol NR-LDPC R = 1/10';
        end
        rng(20261216 + 100*caseIdx + schemeIdx);
        for snrIdx = 1:numel(cfg.snr)
            esn0dB = cfg.snr(snrIdx);
            stats = simulatePoint(scheme,esn0dB,cfg,channelFilter, ...
                nSc,payload,codeRate,frequencyInterleaver,targetErrors,maxFrames.(scheme),zeroStop.(scheme));
            row = table(string(cfg.key),string(cfg.title),cfg.KdB,cfg.fd,cfg.nbi, ...
                string(scheme),string(schemeLabel),esn0dB,esn0dB-10*log10(2*codeRate), ...
                stats.ber,stats.bler,stats.bitErrors,stats.totalBits,stats.blockErrors,stats.totalBlocks, ...
                'VariableNames',{'Scenario','ScenarioTitle','K_dB','Doppler_Hz','NBI','Scheme','SchemeLabel', ...
                'EsN0_dB','EbN0_dB','BER','BLER','BitErrors','TotalBits','BlockErrors','TotalBlocks'});
            results = [results;row]; %#ok<AGROW>
            fprintf('%s | %s | Es/N0=%5.1f dB | BER=%.4g | BLER=%.4g | frames=%d\n', ...
                cfg.key,scheme,esn0dB,stats.ber,stats.bler,stats.totalBlocks);
        end
        writetable(results,fullfile(outDir,'simulation_results.csv'));
        save(fullfile(outDir,'simulation_results.mat'),'results','cases','frequencyInterleaver');
    end
end

summary = makeSummary(results);
writetable(summary,fullfile(outDir,'required_snr_ber_1e-3.csv'));
makePlots(results,summary,outDir);
save(fullfile(outDir,'simulation_results.mat'),'results','summary','cases','frequencyInterleaver');
end

function stats = simulatePoint(scheme,esn0dB,cfg,channelFilter,nSc,payload,codeRate,interleaver,targetErrors,maxFrames,zeroStop)
n0 = 10^(-esn0dB/10);
nCoded = 2*nSc;
nbiCount = 19;
nbiIndices = unique(round(linspace(1,nSc,nbiCount)));
nbiMask = zeros(nSc,1);
if cfg.nbi
    nbiMask(nbiIndices) = 1;
end
bitErrors = 0;
blockErrors = 0;
frames = 0;
while frames < maxFrames
    frames = frames + 1;
    h = ricianChannel(channelFilter,cfg.KdB);
    if strcmp(scheme,'chase')
        bits = randi([0 1],nCoded,1);
        tx = nrSymbolModulate(bits,'QPSK');
        combinedLLR = zeros(nCoded,1);
        for symbolIdx = 1:10
            noise = sqrt(n0/2)*(randn(nSc,1)+1j*randn(nSc,1));
            interference = sqrt(nbiMask/2).*(randn(nSc,1)+1j*randn(nSc,1));
            rx = h(symbolIdx)*tx + noise + interference;
            combinedLLR = combinedLLR + qpskLLR(rx,h(symbolIdx),n0+nbiMask);
        end
        decoded = combinedLLR < 0;
        errors = sum(decoded ~= bits);
    else
        bits = randi([0 1],payload,1);
        crcBits = nrCRCEncode(bits,'16');
        codeBlock = nrCodeBlockSegmentLDPC(crcBits,2);
        codeword = nrLDPCEncode(codeBlock,2);
        rateMatched = nrRateMatchLDPC(codeword,nCoded,0,'QPSK',1);
        txBits = rateMatched(interleaver);
        tx = nrSymbolModulate(txBits,'QPSK');
        noise = sqrt(n0/2)*(randn(nSc,1)+1j*randn(nSc,1));
        interference = sqrt(nbiMask/2).*(randn(nSc,1)+1j*randn(nSc,1));
        rx = h(1)*tx + noise + interference;
        receivedLLR = qpskLLR(rx,h(1),n0+nbiMask);
        baseLLR = zeros(nCoded,1);
        baseLLR(interleaver) = receivedLLR;
        recovered = nrRateRecoverLDPC(baseLLR,payload,codeRate,0,'QPSK',1);
        decodedBlock = nrLDPCDecode(recovered,2,50,'Algorithm','Layered belief propagation');
        [decodedCRC,~] = nrCodeBlockDesegmentLDPC(decodedBlock,2,length(crcBits));
        [decoded,crcError] = nrCRCDecode(decodedCRC,'16');
        errors = sum(decoded ~= bits);
        blockErrors = blockErrors + double(crcError ~= 0 || errors > 0);
    end
    bitErrors = bitErrors + errors;
    if strcmp(scheme,'chase')
        blockErrors = blockErrors + double(errors > 0);
    end
    minFrames = 100;
    if frames >= minFrames && bitErrors >= targetErrors
        break
    end
    if frames >= zeroStop && bitErrors == 0
        break
    end
end
totalBits = frames*length(bits);
stats.bitErrors = bitErrors;
stats.totalBits = totalBits;
stats.blockErrors = blockErrors;
stats.totalBlocks = frames;
stats.ber = bitErrors/totalBits;
stats.bler = blockErrors/frames;
end

function filter = makeChannelFilter(fd,symbolInterval)
dataSymbolIndices = [1 2 3 5 6 8 9 10 12 13];
correlation = besselj(0,2*pi*fd*symbolInterval*abs(dataSymbolIndices-dataSymbolIndices'));
covariance = correlation;
covariance = (covariance+covariance')/2 + 1e-10*eye(10);
filter = chol(covariance,'lower');
end

function h = ricianChannel(filter,KdB)
g = filter*(randn(10,1)+1j*randn(10,1))/sqrt(2);
if isinf(KdB)
    h = ones(10,1);
else
    K = 10^(KdB/10);
    h = sqrt(K/(K+1)) + sqrt(1/(K+1))*g;
end
end

function llr = qpskLLR(rx,h,noiseVariance)
equalized = rx/h;
effectiveVariance = noiseVariance/abs(h)^2;
llr = zeros(2*length(rx),1);
llr(1:2:end) = 2*sqrt(2)*real(equalized)./effectiveVariance;
llr(2:2:end) = 2*sqrt(2)*imag(equalized)./effectiveVariance;
end

function summary = makeSummary(results)
summary = table();
scenarioNames = unique(results.Scenario,'stable');
for i = 1:numel(scenarioNames)
    scenario = scenarioNames(i);
    scenarioRows = results(results.Scenario == scenario,:);
    chaseRows = scenarioRows(scenarioRows.Scheme == "chase",:);
    ldpcRows = scenarioRows(scenarioRows.Scheme == "ldpc",:);
    chaseEsN0 = requiredSNR(chaseRows.EsN0_dB,chaseRows.BER,chaseRows.TotalBits,1e-3);
    ldpcEsN0 = requiredSNR(ldpcRows.EsN0_dB,ldpcRows.BER,ldpcRows.TotalBits,1e-3);
    offset = 10*log10(2*0.1);
    row = table(scenario,scenarioRows.ScenarioTitle(1),scenarioRows.K_dB(1),scenarioRows.Doppler_Hz(1),scenarioRows.NBI(1), ...
        chaseEsN0,ldpcEsN0,chaseEsN0-ldpcEsN0,chaseEsN0-offset,ldpcEsN0-offset,chaseEsN0-ldpcEsN0, ...
        'VariableNames',{'Scenario','ScenarioTitle','K_dB','Doppler_Hz','NBI','Chase_EsN0_dB','LDPC_EsN0_dB', ...
        'LDPC_Gain_EsN0_dB','Chase_EbN0_dB','LDPC_EbN0_dB','LDPC_Gain_EbN0_dB'});
    summary = [summary;row]; %#ok<AGROW>
end
end

function value = requiredSNR(x,ber,totalBits,target)
value = NaN;
for i = 1:numel(x)-1
    y1 = max(ber(i),0.5/totalBits(i));
    y2 = max(ber(i+1),0.5/totalBits(i+1));
    if y1 >= target && y2 <= target && y1 > y2
        fraction = (log10(y1)-log10(target))/(log10(y1)-log10(y2));
        value = x(i)+fraction*(x(i+1)-x(i));
        return
    end
end
end

function makePlots(results,summary,outDir)
scenarioNames = unique(results.Scenario,'stable');
fig = figure('Visible','off','Color','w','Position',[100 100 1500 1050]);
layout = tiledlayout(fig,3,2,'Padding','compact','TileSpacing','compact');
for i = 1:numel(scenarioNames)
    rows = results(results.Scenario == scenarioNames(i),:);
    ax = nexttile(layout);
    chase = rows(rows.Scheme == "chase",:);
    ldpc = rows(rows.Scheme == "ldpc",:);
    semilogy(ax,chase.EsN0_dB,plotBER(chase),'-o','LineWidth',1.5,'MarkerSize',5,'Color',[0.85 0.2 0.2]);
    hold(ax,'on');
    semilogy(ax,ldpc.EsN0_dB,plotBER(ldpc),'-s','LineWidth',1.5,'MarkerSize',5,'Color',[0.05 0.35 0.75]);
    yline(ax,1e-3,':','Color',[0.3 0.3 0.3]);
    grid(ax,'on');
    ax.YScale = 'log';
    ax.YLim = [1e-5 1];
    title(ax,rows.ScenarioTitle(1),'Interpreter','none');
    xlabel(ax,'E_s/N_0 per QPSK subcarrier symbol (dB)');
    ylabel(ax,'BER');
    if i == 1
        legend(ax,{'10-symbol Chase','Single-symbol NR-LDPC R = 1/10','BER = 10^{-3}'},'Location','southwest');
    end
end
title(layout,'Single-symbol low-rate LDPC versus 10-symbol LLR Chase');
exportgraphics(fig,fullfile(outDir,'ber_comparison.png'),'Resolution',180);
close(fig);

fig = figure('Visible','off','Color','w','Position',[100 100 1200 600]);
valid = isfinite(summary.Chase_EsN0_dB) & isfinite(summary.LDPC_EsN0_dB);
if any(valid)
    barData = [summary.Chase_EsN0_dB(valid),summary.LDPC_EsN0_dB(valid)];
    b = bar(barData);
    b(1).FaceColor = [0.85 0.2 0.2];
    b(2).FaceColor = [0.05 0.35 0.75];
    set(gca,'XTickLabel',cellstr(summary.ScenarioTitle(valid)),'XTickLabelRotation',15);
    legend({'10-symbol Chase','Single-symbol NR-LDPC'},'Location','best');
else
    text(0.5,0.5,'No BER = 10^{-3} threshold in the simulated range','HorizontalAlignment','center');
end
ylabel('Required E_s/N_0 at BER = 10^{-3} (dB)');
grid on;
title('Required SNR comparison');
exportgraphics(fig,fullfile(outDir,'required_snr_comparison.png'),'Resolution',180);
close(fig);

fig = figure('Visible','off','Color','w','Position',[100 100 1200 650]);
layout = tiledlayout(fig,2,3,'Padding','compact','TileSpacing','compact');
for i = 1:numel(scenarioNames)
    rows = results(results.Scenario == scenarioNames(i) & results.Scheme == "ldpc",:);
    ax = nexttile(layout);
    semilogy(ax,rows.EsN0_dB,plotBER(rows),'-s','LineWidth',1.5,'Color',[0.05 0.35 0.75]);
    hold(ax,'on');
    bler = rows.BLER;
    bler(bler == 0) = NaN;
    semilogy(ax,rows.EsN0_dB,bler,'-d','LineWidth',1.5,'Color',[0.1 0.55 0.3]);
    grid(ax,'on');
    ax.YLim = [1e-5 1];
    title(ax,rows.ScenarioTitle(1),'Interpreter','none');
    xlabel(ax,'E_s/N_0 (dB)');
    ylabel(ax,'Error rate');
    if i == 1
        legend(ax,{'BER','BLER'},'Location','southwest');
    end
end
title(layout,'Single-symbol NR-LDPC BER and BLER');
exportgraphics(fig,fullfile(outDir,'ldpc_ber_bler.png'),'Resolution',180);
close(fig);
end

function values = plotBER(rows)
values = max(rows.BER,0.5./rows.TotalBits);
end
