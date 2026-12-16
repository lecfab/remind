# |  (C) 2006-2024 Potsdam Institute for Climate Impact Research (PIK)
# |  authors, and contributors see CITATION.cff file. This file is part
# |  of REMIND and licensed under AGPL-3.0-or-later. Under Section 7 of
# |  AGPL-3.0, you are granted additional permissions described in the
# |  REMIND License Exception, version 1.0 (see LICENSE file).
# |  Contact: remind@pik-potsdam.de

# Nash price update with a delayed-response model (cm_nash_priceUpdate = delayedResponse).
# Called from modules/80_optimization/nash/postsolve.gms after each Nash iteration:
#   reads  nash_state.gdx   (price and surplus history of all iterations so far)
#   writes nash_update.gdx  (p80_pvp_external: prices for the next iteration)
#   appends one line per trade item to nashPriceUpdate_log.csv
#
# Model, per trade item, for each market m (one time step) and iteration k:
#   z(m,k+1) - z(m,k) = a * ( e * V(m) * ln(p(m,k+1) / pStar(m)) - z(m,k) )
# with z the surplus, p the price, V the global market volume, a the share of the gap closed per
# iteration, e the long-run slope and pStar the market-clearing price.
# This is linear in ln p(m,k+1) and z(m,k) with one intercept per market, so a, e and pStar are
# estimated by least squares from the last iterations (pooled over the time steps of a trade item).
# The next price is moved towards the estimated pStar. If the fit is not usable for a trade item,
# no price is returned for it and GAMS keeps its own (tatonnement) update.
#
# The script is stateless: everything is recomputed from the history stored in the gdx.

nashPar <- list(
  window  = 6,     # number of past iteration-to-iteration transitions used in the fit
  minObs  = 4,     # minimum number of usable transitions
  minR2   = 0.6,   # minimum share of variance explained (after removing market means);
                   #   pure noise already gives about 0.5, because the surplus appears on both sides of the regression
  aMin    = 0.05,  # accepted range of the share of the gap closed per iteration
  aMax    = 1,
  eMin    = 0.02,  # accepted range of the long-run slope [relative surplus per relative price change]
  eMax    = 50,
  relax   = 0.5,   # share of the distance to the estimated market-clearing price covered in one step
  lead    = 0,     # 0: aim at pStar; 1: aim at the price that brings the next surplus to zero under the model
  maxStep = 0.1,   # largest allowed absolute change of ln(price) in one iteration
  trust   = 3,     # the change of ln(price) is also limited to 'trust' times the largest change that the
                   #   default update proposes for any time step of the trade item
  minVol  = 1e-3   # markets with a volume below minVol times the median volume of the trade item are left out
)

# Fit and price proposal for one trade item.
#   P: prices   [market x iteration 1..K],  price used in the regional solves of iteration k
#   Z: surplus  [market x iteration 1..K],  surplus resulting from iteration k
#   V: global market volume per market
#   ok: logical per iteration, FALSE if a region was infeasible (such iterations are not used)
#   pDefault: prices proposed by the default update for iteration K+1 (optional, used to limit the step)
# Returns list(used, reason, nObs, a, e, r2, pNew).
nashDelayedResponse <- function(P, Z, V, ok, pDefault = NULL, par = nashPar) {
  K <- ncol(P)
  res <- list(used = FALSE, reason = "", nObs = 0L, a = NA_real_, e = NA_real_, r2 = NA_real_,
              pNew = rep(NA_real_, nrow(P)))
  fail <- function(reason) {
    res$reason <- reason
    res
  }
  if (K < par$minObs + 1) return(fail("too few iterations"))
  if (!isTRUE(ok[K])) return(fail("current iteration has an infeasible region"))

  k <- seq(max(1, K - par$window), K - 1)   # transitions k -> k+1
  k <- k[ok[k] & ok[k + 1]]
  res$nObs <- length(k)
  if (length(k) < par$minObs) return(fail("too few usable iterations"))

  # markets with valid data in all iterations used
  cols <- sort(unique(c(k, k + 1)))
  mOk <- is.finite(V) & V > 0 & V >= par$minVol * median(V[is.finite(V) & V > 0]) &
    apply(P[, cols, drop = FALSE], 1, function(x) all(is.finite(x) & x > 0)) &
    apply(Z[, cols, drop = FALSE], 1, function(x) all(is.finite(x)))
  if (sum(mOk) < 1) return(fail("no market with valid data"))

  y  <- (Z[mOk, k + 1, drop = FALSE] - Z[mOk, k, drop = FALSE]) / V[mOk]
  x1 <- log(P[mOk, k + 1, drop = FALSE])
  x2 <- Z[mOk, k, drop = FALSE] / V[mOk]

  # remove market means (one intercept per market), then pooled least squares
  yc  <- as.vector(y  - rowMeans(y))
  x1c <- as.vector(x1 - rowMeans(x1))
  x2c <- as.vector(x2 - rowMeans(x2))
  tss <- sum(yc^2)
  if (!(tss > 0) || !(sum(x1c^2) > 0) || !(sum(x2c^2) > 0)) return(fail("no variation in the history"))
  fit <- lm.fit(cbind(x1c, x2c), yc)
  if (fit$rank < 2 || any(!is.finite(fit$coefficients))) return(fail("regressors are collinear"))

  b1 <- unname(fit$coefficients[1])    # = a * e
  a  <- -unname(fit$coefficients[2])
  e  <- b1 / a
  res$a  <- a
  res$e  <- e
  res$r2 <- 1 - sum(fit$residuals^2) / tss
  if (!is.finite(a) || a < par$aMin || a > par$aMax) return(fail("a outside accepted range"))
  if (!is.finite(e) || e < par$eMin || e > par$eMax) return(fail("e outside accepted range"))
  if (res$r2 < par$minR2) return(fail("fit explains too little"))

  # market-clearing price: the price at which the model predicts no surplus change at zero surplus
  lnpStar <- rowMeans(x1) - (rowMeans(y) + a * rowMeans(x2)) / b1
  target  <- lnpStar - par$lead * (1 - a) / b1 * Z[mOk, K] / V[mOk]
  step    <- par$relax * (target - log(P[mOk, K]))
  maxStep <- par$maxStep
  if (!is.null(pDefault)) {
    stepDefault <- abs(log(pDefault[mOk] / P[mOk, K]))
    stepDefault <- stepDefault[is.finite(stepDefault)]
    if (length(stepDefault) > 0) maxStep <- min(maxStep, par$trust * max(stepDefault))
  }
  step    <- pmin(maxStep, pmax(-maxStep, step))
  if (any(!is.finite(step))) return(fail("non-finite price step"))

  res$pNew[mOk] <- P[mOk, K] * exp(step)
  res$used <- TRUE
  res$reason <- "ok"
  res
}

# Convert a long table (t, trade, iter, value) of one trade item into a [market x iteration] matrix.
# Entries missing in the table get the value 'fill' (gdx files do not store zeros).
nashToMatrix <- function(df, years, K, fill) {
  m <- matrix(fill, nrow = length(years), ncol = K, dimnames = list(years, seq_len(K)))
  df <- df[df$t %in% years & df$iter >= 1 & df$iter <= K, , drop = FALSE]
  m[cbind(match(df$t, years), df$iter)] <- df$value
  m
}

nashMain <- function(stateFile = "nash_state.gdx", updateFile = "nash_update.gdx",
                     logFile = "nashPriceUpdate_log.csv") {
  suppressPackageStartupMessages(library(gamstransfer))
  if (file.exists(updateFile)) file.remove(updateFile)

  m <- Container$new(stateFile)
  rd <- function(name, cols) {
    rec <- m[name]$records
    if (is.null(rec)) rec <- as.data.frame(matrix(nrow = 0, ncol = length(cols)))
    rec <- as.data.frame(lapply(rec[seq_along(cols)], function(x) if (is.factor(x)) as.character(x) else x),
                         stringsAsFactors = FALSE)
    names(rec) <- cols
    for (n in intersect(c("t", "iter"), cols)) rec[[n]] <- as.integer(rec[[n]])
    rec
  }
  price   <- rd("p80_pvp_iter",         c("t", "trade", "iter", "value"))
  surplus <- rd("p80_surplus",          c("t", "trade", "iter", "value"))
  volume  <- rd("p80_globMarketVolume", c("t", "trade", "value"))
  repy    <- rd("p80_repy_iteration",   c("regi", "info", "iter", "value"))
  if (nrow(price) == 0 || !any(repy$info == "modelstat")) stop("nash_state.gdx contains no price or no solver status")
  tradePe <- rd("tradePe", "trade")$trade
  regi    <- rd("regi", "regi")$regi
  startyear <- m["cm_startyear"]$records$value

  # current iteration: the last one with a solver status
  # (p80_pvp_iter already holds the GAMS proposal for the next iteration; it is not used here)
  K <- max(repy$iter[repy$info == "modelstat"])
  years <- sort(unique(price$t[price$t >= startyear]))

  # iterations in which all regions were solved (model status 2 or 7); a missing status means not solved
  stat <- repy[repy$info == "modelstat" & repy$value %in% c(2, 7), ]
  ok <- vapply(seq_len(K), function(k) all(regi %in% stat$regi[stat$iter == k]), logical(1))

  out <- NULL
  log <- NULL
  for (trade in c("good", tradePe)) {
    P <- nashToMatrix(price[price$trade == trade, ],     years, K, NA_real_)
    Z <- nashToMatrix(surplus[surplus$trade == trade, ], years, K, 0)
    vol <- volume[volume$trade == trade, ]
    V <- vol$value[match(years, vol$t)]
    pDef <- price[price$trade == trade & price$iter == K + 1, ]
    r <- nashDelayedResponse(P, Z, V, ok, pDefault = pDef$value[match(years, pDef$t)])
    if (r$used) {
      sel <- is.finite(r$pNew)
      out <- rbind(out, data.frame(t = as.character(years[sel]), trade = trade, value = r$pNew[sel],
                                   stringsAsFactors = FALSE))
    }
    log <- rbind(log, data.frame(iteration = K, trade = trade, used = r$used, reason = r$reason, nObs = r$nObs,
                                 a = signif(r$a, 4), e = signif(r$e, 4), r2 = signif(r$r2, 4),
                                 stringsAsFactors = FALSE))
  }
  write.table(log, logFile, sep = ",", row.names = FALSE, quote = FALSE,
              append = file.exists(logFile), col.names = !file.exists(logFile))
  message("nashPriceUpdate.R, iteration ", K, ": delayed-response update used for ",
          if (any(log$used)) paste(log$trade[log$used], collapse = ", ") else "no trade item")

  w <- Container$new()
  if (is.null(out)) out <- data.frame(t = character(0), trade = character(0), value = numeric(0))
  w$addParameter("p80_pvp_external", domain = c("*", "*"), records = out,
                 description = "prices for the next Nash iteration from nashPriceUpdate.R")
  w$write(updateFile)
  invisible(log)
}

# run only when called as a script (Rscript nashPriceUpdate.R), not when sourced
if (sys.nframe() == 0L) nashMain()
