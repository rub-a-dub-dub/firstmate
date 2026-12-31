launch("idle")
log("-- crash recovery"); cmd("watch","1"); slack(); mode("work"); wait(lambda:state()=="Working",10); p=runners(); 
for x in p: os.kill(x,9)
log("killed runner",p); mode("idle"); time.sleep(3); check("no runner",not runners())
W=Watcher(); check("watcher restarts a runner",wait(lambda:len(runners())==1,30)); check("job that ended around the crash is still pushed",wait(lambda:W.p.poll() is not None,40)); log("watch.out:",W.out()); check("stop wake after recovery","skydive-stopped" in W.out()); time.sleep(1); slack(); clearq()