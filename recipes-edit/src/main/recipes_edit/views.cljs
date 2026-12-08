(ns recipes-edit.views
  (:require [clojure.string :as str]
            [re-frame.core :as rf]
            [reagent.core :as r]
            [recipes-edit.events :as events]
            [recipes-edit.model :as model]
            [recipes-edit.subs :as subs]))

(defn- resize-textarea! [textarea]
  (when textarea
    (set! (.. textarea -style -height) "auto")
    (let [style (js/window.getComputedStyle textarea)
          adjustment (if (= "border-box" (.-boxSizing style))
                       (+ (js/parseFloat (.-borderTopWidth style))
                          (js/parseFloat (.-borderBottomWidth style)))
                       (- (+ (js/parseFloat (.-paddingTop style))
                             (js/parseFloat (.-paddingBottom style)))))]
      (set! (.. textarea -style -height)
            (str (+ (.-scrollHeight textarea) adjustment) "px")))))

(defn- auto-sizing-textarea []
  (let [textarea (atom nil)
        resize! (fn [_] (resize-textarea! @textarea))]
    (r/create-class
     {:component-did-mount resize!
      ;; The controlled child applies its value before this parent lifecycle.
      :component-did-update resize!
      :reagent-render
      (fn [props]
        [:textarea (assoc props :ref #(reset! textarea %))])})))

(defn- animate-ingredient! [element frames]
  (when (and (fn? (.-animate element))
             (not (.. js/window (matchMedia "(prefers-reduced-motion: reduce)") -matches)))
    (.animate element (clj->js frames) #js {:duration 200 :easing "ease-out"})))

(defn- remove-ingredient! [event index ingredient]
  (when-not (model/blank-ingredient? ingredient)
    (let [row (.. event -currentTarget -parentElement)
          rect (.getBoundingClientRect row)
          ghost (.cloneNode row true)]
      (when (and (fn? (.-animate ghost))
                 (not (.. js/window (matchMedia "(prefers-reduced-motion: reduce)") -matches)))
        (doseq [[source target] (map vector
                                     (array-seq (.querySelectorAll row "input"))
                                     (array-seq (.querySelectorAll ghost "input")))]
          (set! (.-value target) (.-value source)))
        (doseq [node (array-seq (.querySelectorAll ghost "[id]"))]
          (.removeAttribute node "id"))
        (.setAttribute ghost "aria-hidden" "true")
        (.setAttribute ghost "inert" "")
        (set! (.-cssText (.-style ghost))
              (str "position:fixed;pointer-events:none;z-index:10;margin:0;"
                   "left:" (.-left rect) "px;top:" (.-top rect) "px;width:" (.-width rect) "px"))
        (.appendChild (.-body js/document) ghost)
        (let [animation (animate-ingredient! ghost [{:opacity 1 :transform "translateX(0)"}
                                                    {:opacity 0 :transform "translateX(-12px)"}])
              cleanup #(.remove ghost)]
          (set! (.-onfinish animation) cleanup)
          (set! (.-oncancel animation) cleanup)))))
  (rf/dispatch [::events/remove-ingredient index]))

(defn- ingredient-control [_index _control _value _messages version _saving?]
  (let [last-messages (atom nil)
        last-version (atom version)]
    (fn [index control value messages version saving?]
      (when (not= version @last-version)
        (reset! last-messages nil)
        (reset! last-version version))
      (when (seq messages) (reset! last-messages messages))
      (let [name? (= control :name)
            id (str "ingredient-" (if name? "name-" "amount-unit-") index)
            helper-id (str id "-helper")
            label (if name? "Zutat" "Menge/Einheit")]
        [:div.ingredient-control
         [:input.min-w-0
          (cond-> {:type "text"
                   :id id
                   :placeholder label
                   :aria-label label
                   :read-only saving?
                   :value value
                   :on-change #(rf/dispatch [(if name? ::events/set-ingredient-name
                                                 ::events/set-ingredient-amount-unit)
                                             index (.. % -target -value)])}
            (seq messages) (assoc :aria-invalid "true" :aria-describedby helper-id))]
         [:div.ingredient-error {:class (when (seq messages) "visible")
                                 :aria-hidden (when-not (seq messages) "true")}
          [:div
           (when @last-messages
             [:small {:id helper-id :role (when (seq messages) "alert")}
              (str/join " " @last-messages)])]]]))))

(defn- ingredient-row [index ingredient errors version saving? on-remove]
  [:div.flex.flex-row.gap-1.items-start {:key index}
   [ingredient-control index :amount-unit (model/format-amount-unit ingredient) (:amount-unit errors) version saving?]
   [ingredient-control index :name (:name ingredient) (:name errors) version saving?]
   [:button.outline
    {:type "button"
     :aria-label "Zutat entfernen"
     :title "Zutat entfernen"
     :disabled saving?
     :on-click #(on-remove % index ingredient)}
    "-"]])

(defn- ingredient-list []
  (let [container (atom nil)
        observer (atom nil)
        removing (atom nil)]
    (r/create-class
     {:component-did-mount
      (fn [_]
        (when (exists? js/MutationObserver)
          (let [watcher (js/MutationObserver.
                         (fn [records]
                           (when (and @removing
                                      (some #(pos? (.-length (.-removedNodes %))) (array-seq records)))
                             (let [{:keys [index tops following]} @removing]
                               (doseq [[position node] (map-indexed vector (array-seq (.-children @container)))
                                       :when (and (>= position index) (< (inc position) (count tops)))]
                                 (let [offset (- (nth tops (inc position)) (.-top (.getBoundingClientRect node)))]
                                   (animate-ingredient! node [{:transform (str "translateY(" offset "px)")}
                                                              {:transform "translateY(0)"}])))
                               (doseq [[node top] following
                                       :when (.-isConnected node)]
                                 (let [offset (- top (.-top (.getBoundingClientRect node)))]
                                   (animate-ingredient! node [{:transform (str "translateY(" offset "px)")}
                                                              {:transform "translateY(0)"}]))))
                             (reset! removing nil))
                           (doseq [record (array-seq records)
                                   node (array-seq (.-addedNodes record))]
                             (when (= 1 (.-nodeType node))
                               (animate-ingredient! node [{:opacity 0 :transform "translateY(-8px)"}
                                                          {:opacity 1 :transform "translateY(0)"}])))))]
            (.observe watcher @container #js {:childList true})
            (reset! observer watcher))))
      :component-will-unmount
      (fn [_] (when @observer (.disconnect @observer)))
      :reagent-render
      (fn [ingredients errors version saving?]
        [:div {:ref #(reset! container %)}
         (doall
          (map-indexed
           (fn [index ingredient]
             (ingredient-row index ingredient (get errors index) version saving?
                             (fn [event index ingredient]
                               (when-not (model/blank-ingredient? ingredient)
                                 (reset! removing
                                         {:index index
                                          :tops (mapv #(.-top (.getBoundingClientRect %))
                                                      (array-seq (.-children @container)))
                                          :following (loop [node (.-nextElementSibling @container)
                                                            result []]
                                                       (if node
                                                         (recur (.-nextElementSibling node)
                                                                (conj result [node (.-top (.getBoundingClientRect node))]))
                                                         result))}))
                               (remove-ingredient! event index ingredient))))
           ingredients))])})))

(defn- return-action [{:keys [route status]}]
  [:a
   {:href (if (= :edit (:page route)) (str "/recipe/" (:id route)) "/")
    :aria-disabled (= :saving status)
    :tab-index (when (= :saving status) -1)}
   (if (= :edit (:page route)) "Zurück zum Rezept" "Zurück zur Übersicht")])

(defn- recipe-form-content [{:keys [form baseline status name-error? name-errors inspiration-errors ingredient-errors ingredient-structure-version pending-save? unresolved-saved-fields inspirations-conflict? feedback inspirations-online save-failed?] :as state} remember-focus!]
  (let [busy? (= :saving status)
        authorized? (= :allowed (:authorization state))
        dirty? (or pending-save? inspirations-conflict? (seq unresolved-saved-fields) (model/dirty? form baseline))]
    [:form
     {:no-validate true
      :on-submit (fn [event]
                   (.preventDefault event)
                   (remember-focus! event)
                   (rf/dispatch [::events/save]))}
     [:fieldset
      [:input.min-w-0
       (cond-> {:type "text"
                :id "name"
                :name "name"
                :placeholder "Name"
                :aria-label "Name"
                :read-only busy?
                :value (:name form)
                :on-change #(rf/dispatch [::events/set-name (.. % -target -value)])}
         name-error? (assoc :aria-invalid "true" :aria-describedby "name-helper"))]
      (when name-error?
        [:small#name-helper {:role "alert"} "Name darf nicht leer sein. " (str/join " " name-errors)])
      [:h2 "Zutaten"]
      [ingredient-list (:ingredients form) ingredient-errors ingredient-structure-version busy?]
      [:h2 "Zubereitung"]
      [auto-sizing-textarea
       {:id "method"
        :name "method"
        :aria-label "Zubereitung"
        :read-only busy?
        :rows 4
        :value (:method form)
        :style {:scrollbar-width "none"}
        :on-change (fn [event]
                     (resize-textarea! (.-target event))
                     (rf/dispatch [::events/set-method (.. event -target -value)]))}]
      (when inspirations-online
        [:<>
         [:h2 "Inspirationen"]
         (doall
          (map-indexed
           (fn [index inspiration]
             (let [errors (get inspiration-errors index)
                   helper-id (str "inspiration-helper-" index)]
               [:div {:key index}
                [:input.min-w-0
                 (cond-> {:type "url"
                          :id (str "inspiration-" index)
                          :placeholder "Link"
                          :aria-label "Link"
                          :read-only busy?
                          :value inspiration
                          :on-change #(rf/dispatch [::events/set-inspiration index (.. % -target -value)])}
                   (seq errors) (assoc :aria-invalid "true" :aria-describedby helper-id))]
                [:div.inspiration-error {:data-visible (boolean (seq errors))
                                         :aria-hidden (not (seq errors))}
                 [:div
                  [:small (cond-> {:id helper-id}
                            (seq errors) (assoc :role "alert"))
                   "Bitte eine gültige HTTP- oder HTTPS-URL eingeben. "
                   (str/join " " errors)]]]]))
           (:inspirations form)))
         (when inspirations-conflict?
           [:section {:aria-labelledby "inspirations-conflict-title"}
            [:h3#inspirations-conflict-title "Gespeicherte Inspirationen gefunden"]
            [:p "Deine Eingaben unterscheiden sich von den gespeicherten Inspirationen. Wähle, welche Liste du behalten möchtest, bevor du speicherst."]
            (if-let [urls (seq (remove str/blank? (:inspirations baseline)))]
              [:ul (doall (map-indexed (fn [index url] ^{:key index} [:li url]) urls))]
              [:p "Es sind keine Inspirationen gespeichert."])
            [:button.outline {:type "button"
                              :on-click #(rf/dispatch [::events/resolve-inspirations-conflict :saved])}
             "Gespeicherte Inspirationen übernehmen"]
            [:button.outline {:type "button"
                              :on-click #(rf/dispatch [::events/resolve-inspirations-conflict :draft])}
             "Eigene Inspirationen verwenden und gespeicherte ersetzen"]])])]
     (when (= :error (:kind feedback))
       [:p.feedback.error {:role "alert"} (:message feedback)])
     (when (seq unresolved-saved-fields)
       [:p.feedback.warning {:role "status" :aria-live "polite"}
        "Gespeicherte Werte konnten nicht geladen werden. Diese Eingaben bleiben beim Verwerfen erhalten."])
     (when dirty?
       [:p.feedback.warning {:role "status" :aria-live "polite"}
        "Ungespeicherte Änderungen."])
     (when (= :success (:kind feedback))
       [:p.feedback.success.save-feedback {:role "status" :aria-live "polite"}
        (:message feedback)])
     [:div.flex.flex-wrap.gap-2
      [:button.w-auto!.max-w-full
       (cond-> {:type "submit" :disabled (or busy? (= :outcome-unknown status) inspirations-conflict? (not authorized?) (not dirty?))}
         busy? (assoc :aria-busy "true"))
       (if save-failed? "Erneut speichern" "Speichern")]
      [:button.outline.w-auto!.max-w-full
       {:type "button"
        :disabled (or busy? (not dirty?))
        :on-click #(rf/dispatch [::events/discard])}
       "Änderungen verwerfen"]]
     [:p [return-action state]]]))

(defn- recipe-form []
  (let [focused (atom nil)]
    (r/create-class
     {:component-did-update
      (fn [this old-argv]
        (let [previous (second old-argv)
              current (second (r/argv this))
              target @focused
              active (.-activeElement js/document)]
          (when (and (= :saving (:status previous))
                     (= :idle (:status current))
                     (:save-failed? current)
                     target
                     (.-isConnected target)
                     (not (.-disabled target))
                     (or (nil? active) (= active (.-body js/document))))
            (.focus target #js {:preventScroll true}))
          (when (and (= :saving (:status previous))
                     (not= :saving (:status current)))
            (reset! focused nil))))
      :reagent-render
      (fn [state]
        [recipe-form-content state
         (fn [event]
           (let [target (.-activeElement js/document)]
             (reset! focused (when (.contains (.-currentTarget event) target) target))))])})))

(defn- retain-form? [state]
  (or (:pending-save? state) (:inspirations-conflict? state) (seq (:unresolved-saved-fields state))))

(defn- save-error-boundary []
  (r/create-class
   {:component-did-update
    (fn [this old-argv]
      (let [previous (second old-argv)
            current (second (r/argv this))]
        (when (and (or (= :saving (:status previous))
                       (and (= :loading (:status previous)) (:save-failed? previous))
                       (not= (:save-attempt previous) (:save-attempt current)))
                   (not (#{:saving :loading} (:status current)))
                   (or (:save-failed? current)
                       (= :error (get-in current [:feedback :kind]))
                       (not= :allowed (:authorization current))))
          (when-let [error (.querySelector js/document
                                           (if (= :maintenance (:authorization current))
                                             "#app [role='alert'], #app .feedback.warning"
                                             "#app [role='alert']"))]
            (let [bounds (.getBoundingClientRect error)
                  viewport (.-visualViewport js/window)
                  viewport-top (or (some-> viewport .-offsetTop) 0)
                  header (.querySelector js/document "header-component > header")
                  header-bounds (some-> header .getBoundingClientRect)
                  visible-top (max viewport-top
                                   (or (some-> header-bounds .-bottom) 0)
                                   (or (some-> header-bounds .-height) 0))
                  visible-bottom (+ viewport-top (or (some-> viewport .-height)
                                                     (.. js/document -documentElement -clientHeight)))]
              (when (or (< (.-top bounds) visible-top)
                        (> (.-bottom bounds) visible-bottom))
                (.scrollBy js/window #js {:behavior "instant"
                                          :top (- (.-top bounds)
                                                  (+ visible-top
                                                     (max 0 (/ (- visible-bottom visible-top
                                                                  (- (.-bottom bounds) (.-top bounds))) 2))))})))))))
    :reagent-render (fn [_ content] content)}))

(defn app []
  (let [{:keys [route status feedback] :as state} @(rf/subscribe [::subs/state])]
    [save-error-boundary state
     (case (:authorization state)
       :loading [:<> [:div {:aria-busy "true" :aria-label "Zugriff wird geprüft"}] [return-action state]]
       :authentication-required
       [:<>
        [:h1 "Anmeldung erforderlich"]
        [:p.feedback.error {:role "alert"} "Zum Bearbeiten von Rezepten ist eine Anmeldung erforderlich."]
        (if (retain-form? state)
          [recipe-form state] [return-action state])]
       :maintenance
       [:<>
        [:h1 "Wartungsarbeiten"]
        [:p.feedback.warning {:role "status"} "Während der Wartungsarbeiten ist das Bearbeiten vorübergehend deaktiviert. Lesen bleibt verfügbar; es kann zu Unterbrechungen kommen."]
        (if (retain-form? state)
          [recipe-form state] [return-action state])]
       :forbidden
       [:<>
        [:h1 "Keine Berechtigung"]
        [:p.feedback.error {:role "alert"} "Dein Konto darf Rezepte nicht bearbeiten."]
        (if (retain-form? state)
          [recipe-form state] [return-action state])]
       :error
       [:<>
        [:h1 "Zugriff nicht verfügbar"]
        [:p.feedback.error {:role "alert"} (:authorization-message state)]
        [return-action state]]
       :allowed
       (case (:page route)
         :new (if (= :outcome-unknown status)
                [:<>
                 [:h1 "Speichern unklar"]
                 [:p.feedback.error {:role "alert"} (:message feedback)]
                 [return-action state]]
                [:<> [:h1 "Neues Rezept"] [recipe-form state]])
         :edit [:<>
                [:h1 "Rezept bearbeiten"]
                (case status
                  :loading [:<> [:div {:aria-busy "true" :aria-label "Rezept wird geladen"}] [return-action state]]
                  :not-found [:<> [:p.feedback.error {:role "alert"} "Rezept nicht gefunden."] [return-action state]]
                  :error [:<> [:p.feedback.error {:role "alert"} (:message feedback)] [return-action state]]
                  [recipe-form state])]
         "Page not found.")
       "Page not found.")]))
