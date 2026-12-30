; 运行 z3 Tests/Invariants.smt2。每段求性质的反例，预期前六段和最后一段无解。
; 模型和 Swift / SQLite 的对应条件见 INVARIANTS.md，整数运算假定不溢出。

; 1. PID 缺失映射为 0，目标 PID 必须为正，因此不会误判成可发送的目标。
(declare-const current Int)
(declare-const written Int)
(declare-const allowed Bool)
(declare-const target Int)
(declare-const front Int)
(define-fun sends () Int
  (ite (distinct current written) 0
    (ite (or (not allowed) (<= target 0) (distinct front target)) 0 1)))
(assert (distinct sends (ite (and (= written current) allowed (> target 0) (= front target)) 1 0)))
(set-info :status unsat)
(check-sat)
(reset)

; 2. 归纳步。seen 为合格项的累计大小，saved 为实际保留量，初值均为 0。
; 一旦超出预算，不再取后续小项填空。超大单项自身不消耗预算。
(declare-const limit Int)
(declare-const seen Int)
(declare-const saved Int)
(declare-const size Int)
(define-fun inv ((s Int) (r Int)) Bool
  (and (<= 0 r limit) (<= r s) (=> (<= s limit) (= r s))))
(define-fun total () Int (+ seen (ite (> size limit) 0 size)))
(define-fun keep () Bool (not (or (> size limit) (> total limit))))
(assert (and (> limit 0) (>= size 0) (inv seen saved)))
(assert (not (and (inv 0 0) (inv total (ite keep (+ saved size) saved))
                  (= keep (and (<= seen limit) (<= size (- limit saved)))))))
(set-info :status unsat)
(check-sat)
(reset)

; 3. 每一行对两种聚合的贡献一致，故从空表开始逐行相加结果一致。
(declare-const hits Int)
(assert (or (distinct hits (ite (distinct hits 0) hits 0))
            (distinct (ite (> hits 0) 1 0) (ite (and (distinct hits 0) (> hits 0)) 1 0))))
(set-info :status unsat)
(check-sat)
(reset)

; 4. 拼音的子串匹配在删去空键后保持不变。
(declare-const key String)
(declare-const query String)
(assert (> (str.len query) 0))
(assert (distinct (str.contains key query) (and (distinct key "") (str.contains key query))))
(set-info :status unsat)
(check-sat)
(reset)

; 5. 任取一个文件名。按来源分别计数，视图中有任意一次引用就不能清理。
(declare-const image Int)
(declare-const thumbnail Int)
(declare-const icon Int)
(assert (and (>= image 0) (>= thumbnail 0) (>= icon 0)))
(assert (distinct (= (+ image thumbnail icon) 0) (and (= image 0) (= thumbnail 0) (= icon 0))))
(set-info :status unsat)
(check-sat)
(reset)

; 6. 任取一个看板。冲突忽略只增加缺失的关联，重复执行也不增加。
; 同时检查合并前后的复制总次数，即条目数加重复命中数。
(declare-const primary Bool)
(declare-const duplicate Bool)
(declare-const a Int)
(declare-const b Int)
(define-fun transfer ((p Bool) (d Bool)) Bool (or p (and d (not p))))
(define-fun merged () Bool (transfer primary duplicate))
(assert (or (distinct merged (or primary duplicate)) (distinct merged (transfer merged duplicate))
            (distinct (+ a b 2) (+ 1 (+ a 1 b)))))
(set-info :status unsat)
(check-sat)
(reset)

; 7. 两个连接分别刷新。选择一对仅宽松规则下相等的条目。
; 每个刷新事务同时提交策略和分组依据，读事务只取一个快照。
(declare-const requestedRelaxed Bool)
(declare-const otherRelaxed Bool)
(declare-const interveningCommit Bool)
(define-fun snapshotPolicy () Bool (ite interveningCommit otherRelaxed requestedRelaxed))
(define-fun groupCount () Int (ite interveningCommit (ite otherRelaxed 1 0) (ite requestedRelaxed 1 0)))
(assert (distinct groupCount (ite requestedRelaxed 1 0)))
; 旧版本没有快照内的策略检查，可以返回错误分组。
(set-info :status sat)
(check-sat)
(get-value (requestedRelaxed otherRelaxed interveningCommit groupCount))
; 新版本仅接受策略一致的读快照。
(assert (= snapshotPolicy requestedRelaxed))
(set-info :status unsat)
(check-sat)
