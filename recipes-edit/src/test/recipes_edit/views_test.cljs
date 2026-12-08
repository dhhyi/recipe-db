(ns recipes-edit.views-test
  (:require [cljs.test :refer [deftest is testing]]
            [re-frame.core :as rf]
            [re-frame.db :as db]
            [reagent.core :as r]
            [recipes-edit.model :as model]
            [recipes-edit.views :as views]))

(deftest authorization-screen-preserves-conflict-form
  (doseq [authorization [:authentication-required :forbidden :maintenance]]
    (let [state {:authorization authorization :status :idle :pending-save? false
                 :unresolved-saved-fields #{} :inspirations-conflict? true}
          keep? (#'views/retain-form? state)]
      (is keep? (str authorization)))))

(deftest failed-save-reveals-errors-after-rendering
  (let [document (.-document js/globalThis)
        previous-window (.-window js/globalThis)
        queries (atom [])
        scrolls (atom [])
        bounds (atom #js {:top -100 :bottom -80})
        header-bottom (atom 0)
        header-height (atom 0)
        error #js {:getBoundingClientRect (fn [] @bounds)}
        lifecycle (with-redefs [r/create-class (fn
                                                 ([spec] spec)
                                                 ([spec _] spec))]
                    (#'views/save-error-boundary))
        update! (fn [previous current]
                  (with-redefs [r/argv (fn [_] [nil current])]
                    ((:component-did-update lifecycle) nil [nil previous])))]
    (set! (.-document js/globalThis)
          #js {:documentElement #js {:clientHeight 800}
               :querySelector (fn [selector]
                                (if (= "header-component > header" selector)
                                  #js {:getBoundingClientRect (fn [] #js {:bottom @header-bottom :height @header-height})}
                                  (do (swap! queries conj selector) error)))})
    (set! (.-window js/globalThis)
          #js {:scrollBy #(swap! scrolls conj (js->clj % :keywordize-keys true))})
    (try
      (doseq [[previous current]
              [[{:status :saving} {:status :idle :save-failed? true :authorization :allowed}]
               [{:status :loading :save-failed? true} {:status :idle :save-failed? true :authorization :allowed}]
               [{:status :saving} {:status :idle :authorization :forbidden}]
               [{:status :idle :save-attempt 1 :save-failed? true}
                {:status :idle :save-attempt 2 :save-failed? true :authorization :allowed}]
               [{:status :saving} {:status :idle :authorization :allowed :feedback {:kind :error}}]]]
        (update! previous current))
      (is (= (repeat 5 "#app [role='alert']") @queries))
      (is (= (repeat 5 {:behavior "instant" :top -490}) @scrolls))
      (reset! queries [])
      (doseq [[previous current]
              [[{:status :saving} {:status :idle :authorization :allowed}]
               [{:status :idle :save-failed? true} {:status :idle :save-failed? true}]
               [{:status :saving} {:status :loading :save-failed? true}]
               [{:status :loading} {:status :idle :save-failed? true}]]]
        (update! previous current))
      (is (empty? @queries) "successful saves, edits, and initial loads do not scroll")
      (reset! bounds #js {:top 10 :bottom 30})
      (reset! scrolls [])
      (update! {:status :saving} {:status :idle :save-failed? true})
      (is (empty? @scrolls) "errors already in view do not move the page")
      (reset! header-bottom 50)
      (update! {:status :saving} {:status :idle :save-failed? true})
      (is (= [{:behavior "instant" :top -405}] @scrolls)
          "the sticky header is outside the visible error area")
      (reset! scrolls [])
      (reset! bounds #js {:top 400 :bottom 420})
      (set! (.-visualViewport js/window) #js {:offsetTop 100 :height 300})
      (update! {:status :saving} {:status :idle :save-failed? true})
      (is (= [{:behavior "instant" :top 160}] @scrolls)
          "mobile viewport offsets and keyboard occlusion are respected")
      (reset! scrolls [])
      (reset! bounds #js {:top 1000 :bottom 2000})
      (update! {:status :saving} {:status :idle :save-failed? true})
      (is (= [{:behavior "instant" :top 900}] @scrolls)
          "errors taller than the viewport reveal their beginning")
      (reset! scrolls [])
      (reset! header-bottom 0)
      (reset! header-height 150)
      (reset! bounds #js {:top -1000 :bottom 0})
      (update! {:status :saving} {:status :idle :save-failed? true})
      (is (= [{:behavior "instant" :top -1150}] @scrolls)
          "upward scrolling reserves space for the hidden header to reappear")
      (finally
        (set! (.-document js/globalThis) document)
        (set! (.-window js/globalThis) previous-window)))))

(defn- with-computed-style [style f]
  (let [window (.-window js/globalThis)]
    (set! (.-window js/globalThis) #js {:getComputedStyle (fn [_] style)})
    (try
      (f)
      (finally
        (set! (.-window js/globalThis) window)))))

(deftest textarea-height-accounts-for-box-sizing
  (doseq [[box-sizing expected] [["border-box" "103px"]
                                 ["content-box" "80px"]]]
    (testing box-sizing
      (with-computed-style
        #js {:boxSizing box-sizing
             :borderTopWidth "1.5px"
             :borderBottomWidth "1.5px"
             :paddingTop "8px"
             :paddingBottom "12px"}
        (fn []
          (let [textarea #js {:style #js {:height "400px"}}]
            (js/Object.defineProperty
             textarea "scrollHeight"
             #js {:get (fn []
                         (is (= "auto" (.. textarea -style -height))
                             "clear the old height before measuring to allow shrinking")
                         100)})
            (#'views/resize-textarea! textarea)
            (is (= expected (.. textarea -style -height)))))))))

(deftest textarea-resizes-after-controlled-value-updates
  (with-computed-style
    #js {:boxSizing "border-box"
         :borderTopWidth "1px"
         :borderBottomWidth "1px"}
    (fn []
      (let [lifecycle (with-redefs [r/create-class (fn
                                                     ([spec] spec)
                                                     ([spec _] spec))]
                        (#'views/auto-sizing-textarea))
            textarea #js {:style #js {} :scrollHeight 100}
            [_ props] ((:reagent-render lifecycle) {:value "Persisted method"})
            ref (:ref props)]
        (ref textarea)
        ((:component-did-mount lifecycle) nil)
        (is (= "102px" (.. textarea -style -height)))
        (testing "a programmatic update does not need another ref or change event"
          (set! (.-scrollHeight textarea) 600)
          ((:component-did-update lifecycle) nil)
          (is (= "602px" (.. textarea -style -height))))
        (testing "shorter restored values shrink the textarea"
          (set! (.-scrollHeight textarea) 100)
          ((:component-did-update lifecycle) nil)
          (is (= "102px" (.. textarea -style -height))))
        (testing "unmounted refs are safe"
          (ref nil)
          ((:component-did-update lifecycle) nil))))))

(deftest ingredient-control-connects-inline-errors
  (let [render (#'views/ingredient-control 2 :name "" ["Zutat darf nicht leer sein."] 0 false)
        [_ [_ props] [_ wrapper [_ helper]]] (render 2 :name "" ["Zutat darf nicht leer sein."] 0 false)
        [_ [_ cleared-props] [_ cleared-wrapper [_ retained-helper]]] (render 2 :name "Salz" nil 0 false)
        [_ _ [_ _ [_ removed-helper]]] (render 2 :name "Pepper" nil 1 false)]
    (is (= "true" (:aria-invalid props)))
    (is (= "ingredient-name-2-helper" (:aria-describedby props)))
    (is (= "ingredient-name-2-helper" (get-in helper [1 :id])))
    (is (= "alert" (get-in helper [1 :role])))
    (is (= "visible" (:class wrapper)))
    (is (nil? (:aria-invalid cleared-props)))
    (is (nil? (:aria-describedby cleared-props)))
    (is (= "true" (:aria-hidden cleared-wrapper)))
    (is (= "Zutat darf nicht leer sein." (last retained-helper)))
    (is (nil? removed-helper))))

(deftest saving-keeps-form-mounted-and-controls-read-only
  (let [state {:authorization :allowed :route {:page :edit :id "123"}
               :status :saving :form (model/blank-form) :baseline (model/blank-form)}
        previous @db/app-db]
    (try
      (reset! db/app-db state)
      (let [app (nth (views/app) 2)
            form (#'views/recipe-form-content state (fn [_]))]
        (is (= @#'views/recipe-form (first (nth app 2))))
        (is (not (map? (get-in form [2 1]))))
        (is (true? (get-in form [2 1 1 :read-only])))
        (is (true? (get-in form [2 4 4]))))
      (finally
        (reset! db/app-db previous)
        (rf/clear-subscription-cache!)))))

(deftest unknown-save-outcome-keeps-base-retry-and-draft-presentation
  (let [state {:authorization :allowed :route {:page :edit :id "123"}
               :status :outcome-unknown
               :unresolved-saved-fields #{:inspirations}
               :form (assoc (model/blank-form) :name "Edited")
               :baseline (model/blank-form)}
        form (#'views/recipe-form-content state (fn [_]))
        submit (some #(when (and (vector? %) (= "submit" (get-in % [1 :type]))) %)
                     (tree-seq coll? seq form))
        discard (some #(when (and (vector? %) (= "Änderungen verwerfen" (last %))) %)
                      (tree-seq coll? seq form))]
    (is (some? submit))
    (is (true? (get-in submit [1 :disabled])))
    (is (false? (get-in discard [1 :disabled])))
    (is (#'views/retain-form? (assoc state :authorization :maintenance)))
    (is (#'views/retain-form? (assoc state :authorization :maintenance :status :loading :save-failed? true)))
    (let [previous @db/app-db]
      (try
        (reset! db/app-db (assoc state :route {:page :new}))
        (is (= :p.feedback.error (first (nth (nth (views/app) 2) 2))))
        (finally
          (reset! db/app-db previous)
          (rf/clear-subscription-cache!))))))
