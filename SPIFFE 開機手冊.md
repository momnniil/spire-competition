###### **巢狀SPIRE開啟方式:**



1倍速:



cd \~/spire/spire-tutorials/docker-compose/nested-spire



30倍速:

cd \~/spire/spire-tutorials/docker-compose/nested-spire\_30x



bash scripts/clean-env.sh



//以下指令二選一

bash scripts/set-env.sh x30    # 實驗尺度：設計值 ÷ 30（報告表 1）

bash scripts/set-env.sh real   # 原速：報告 §3.2 的設計值



###### **在 VM 上UI的啟動方式：**



1倍速:



cd \~/spire/spire-tutorials/docker-compose/nested-spire \&\& python3 dashboard/app-smt.py



30倍速:

cd \~/spire/spire-tutorials/docker-compose/nested-spire\_30x \&\& python3 dashboard/app-smt.py



停止運行指令:

kill $(pgrep -f 'python3 dashboard/app-smt.py')



**用本機瀏覽器開模擬畫面方式:**

在 Windows 開一個 PowerShell 視窗，執行下面這行，視窗保持開著，不要關：



ssh -i $env:USERPROFILE\\.ssh\\spire\_vm -p 2222 -N -L 8080:127.0.0.1:8080 -L 8081:127.0.0.1:8081 vboxuser@127.0.0.1



接著用 Windows 的瀏覽器開：



http://127.0.0.1:8080：原速（set-env.sh real）部署的儀表板

http://127.0.0.1:8081：30 倍速（set-env.sh x30）部署的儀表板

（埠號跟著部署的 profile 走，和資料夾無關）



###### **設定 tc 指令不需root權限:**



1. echo 'vboxuser ALL=(root) NOPASSWD: /usr/sbin/tc' > /tmp/tc-netem
2. sudo visudo -cf /tmp/tc-netem \&\& sudo install -m 0440 -o root -g root /tmp/tc-netem /etc/sudoers.d/90-tc-netem
3. sudo -n tc qdisc show dev lo



###### **SPIRE X509-envoy範例開啟方式:**



(以下內容在cmd打)

1\. wsl

2\. sudo systemctl start docker

3\. minikube start --driver=docker

4\. kubectl get pods -n spire -w



複製偷到image到本機上的方法:



1\. $ docker load -i (.tar 位置路徑)



/mnt/c/Users/venus/Downloads/symbank-webapp.tar -> 為以在windows下載區路徑為例



2\. $ minikube image load newzyer/symbank-webapp:latest



3\. 到 Deployment YAML 改 image 路徑為 -> docker.io/newzyer/symbank-webapp:latest









(如果看到以下狀況,或server不正常開啟沒READY)

NAME            READY   STATUS            RESTARTS      AGE

spire-server-0  0/1     CrashLoopBackOff  1 (18s ago)   2d21h



法1:



慢慢等一下加載就好, 甚麼都不用做





\*註:minikube開的外部IP是對虛擬機內部而言, 但我們是在windows下開unix用所以瀏覽器不能開這外部IP(對minikube而言)要另外從minikube導出一可用的外部IP



(打)

$ minikube service <service名稱>



┌───────────┬──────────┬─────────────┬───────────────────────────┐

│ NAMESPACE │   NAME   │ TARGET PORT │            URL            │

├───────────┼──────────┼─────────────┼───────────────────────────┤

│ default   │ frontend │ http/3000   │ http://192.168.49.2:31775 │

└───────────┴──────────┴─────────────┴───────────────────────────┘

🏃  Starting tunnel for service frontend./

│ NAMESPACE │   NAME   │ TARGET PORT │          URL           │

├───────────┼──────────┼─────────────┼────────────────────────┤

│ default   │ frontend │             │ http://127.0.0.1:37737 │

└───────────┴──────────┴─────────────┴────────────────────────┘



http://127.0.0.1:37737->才是瀏覽器可用的, 但跳出這指令狀態該網址又不能用(動態的網址)





改example方式(暫時試驗的workload以取代symbank)



\*註: 第一次在裝置設定要改權限



(打)

$ chmod +x rebuild.sh



1\. 把要得html檔放入example資料夾, 並命名為index.html



2\. 到虛擬機spire的資料夾下git pull



3\. 到spire/spire-tutorials/k8s/envoy-x509/k8s/frontend



(打)

$ ./rebuild.sh



\-> 完工\~ 用 $ minikube service <service名稱> 開啟頁面









內容說明:





89\~94頁-> 實驗不同workload間建立mTLS互動, 網頁後端在此為Server, 網頁前端在此為Client, 網頁前、後端在SPIFFE架構下皆屬workload

