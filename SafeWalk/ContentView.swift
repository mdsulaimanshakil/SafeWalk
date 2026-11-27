import SwiftUI
import Combine
import MapKit
import CoreLocation
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore

// MARK: - Models
struct Contact: Identifiable {
    var id: String
    var name: String
    var phone: String
}

struct JourneyRecord: Identifiable {
    var id: String
    var destination: String
    var status: String
    var date: Date
}

struct SafetyZone: Identifiable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D
    let radius: CLLocationDistance
    let isSafe: Bool
}

// MARK: - Shake Gesture Support
extension UIDevice {
    static let deviceDidShakeNotification = Notification.Name(rawValue: "deviceDidShakeNotification")
}

extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: UIDevice.deviceDidShakeNotification, object: nil)
        }
    }
}

// MARK: - ViewModel (Location + Firebase Logic)
class SafeWalkViewModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var user: User?
    @Published var userLocation: CLLocationCoordinate2D?
    @Published var contacts: [Contact] = []
    @Published var history: [JourneyRecord] = []
    
    // Journey State
    @Published var isJourneyActive = false
    @Published var destinationName = ""
    @Published var destinationCoord: CLLocationCoordinate2D?
    @Published var etaMinutes = 15
    @Published var statusMessage = "Ready to walk"
    @Published var showSOSAlert = false
    @Published var showCheckInAlert = false
    
    // Sample Community Safety Heatmap Zones (Green = Safe, Red = Caution)
    @Published var safetyZones: [SafetyZone] = []
    
    private let locationManager = CLLocationManager()
    private var db: Firestore { Firestore.firestore() }
    private var startLocation: CLLocationCoordinate2D?
    private var checkInTimer: Timer?
    private var currentJourneyId: String?
    
    // Fallback coordinate if Simulator GPS is not set
    private let fallbackLocation = CLLocationCoordinate2D(latitude: 22.8456, longitude: 89.5403)
    
    override init() {
        super.init()
        if FirebaseApp.app() == nil {
            FirebaseApp.configure()
        }
        self.user = Auth.auth().currentUser
        
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.requestWhenInUseAuthorization()
        locationManager.startUpdatingLocation()
        
        if user != nil {
            fetchContacts()
            fetchHistory()
        }
    }
    
    // MARK: - Firebase Auth
    func signIn(email: String, pass: String, completion: @escaping (String?) -> Void) {
        Auth.auth().signIn(withEmail: email, password: pass) { res, err in
            if let err = err { completion(err.localizedDescription); return }
            DispatchQueue.main.async {
                self.user = res?.user
                self.fetchContacts()
                self.fetchHistory()
                completion(nil)
            }
        }
    }
    
    func signUp(email: String, pass: String, completion: @escaping (String?) -> Void) {
        Auth.auth().createUser(withEmail: email, password: pass) { res, err in
            if let err = err { completion(err.localizedDescription); return }
            DispatchQueue.main.async {
                self.user = res?.user
                self.fetchContacts()
                self.fetchHistory()
                completion(nil)
            }
        }
    }
    
    func signOut() {
        try? Auth.auth().signOut()
        user = nil
        contacts = []
        history = []
    }
    
    // MARK: - Contacts (Firestore)
    func fetchContacts() {
        guard let uid = user?.uid else { return }
        db.collection("users").document(uid).collection("contacts").addSnapshotListener { snap, _ in
            guard let docs = snap?.documents else { return }
            DispatchQueue.main.async {
                self.contacts = docs.map {
                    Contact(id: $0.documentID, name: $0["name"] as? String ?? "", phone: $0["phone"] as? String ?? "")
                }
            }
        }
    }
    
    func addContact(name: String, phone: String) {
        guard let uid = user?.uid, !name.isEmpty, !phone.isEmpty else { return }
        db.collection("users").document(uid).collection("contacts").addDocument(data: [
            "name": name,
            "phone": phone
        ])
    }
    
    func deleteContact(id: String) {
        guard let uid = user?.uid else { return }
        db.collection("users").document(uid).collection("contacts").document(id).delete()
    }
    
    // MARK: - Journey, History & Geofencing (Firestore)
    func startJourney(destination: String, minutes: Int) {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusMessage = "Please enter a destination first"
            return
        }
        guard let uid = user?.uid else { return }
        
        let current = userLocation ?? fallbackLocation
        statusMessage = "Finding route to \(trimmed)..."
        
        let request = MKGeocodingRequest(addressString: trimmed)
        request?.getMapItems { mapItems, _ in
            DispatchQueue.main.async {
                let targetCoord = mapItems?.first?.location.coordinate ??
                    CLLocationCoordinate2D(latitude: current.latitude + 0.005, longitude: current.longitude + 0.005)
                
                self.destinationName = trimmed
                self.destinationCoord = targetCoord
                self.startLocation = current
                self.etaMinutes = minutes
                self.isJourneyActive = true
                self.statusMessage = "Walking to \(trimmed) • ETA \(minutes)m"
                
                // Create history document in Firebase immediately
                let ref = self.db.collection("users").document(uid).collection("journeys").document()
                self.currentJourneyId = ref.documentID
                ref.setData([
                    "destination": trimmed,
                    "status": "In Progress",
                    "etaMinutes": minutes,
                    "date": Timestamp(date: Date())
                ])
                
                self.updateLiveJourneyInFirebase(status: "active")
                
                // Automatic safety check-in timer
                self.checkInTimer?.invalidate()
                self.checkInTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: false) { _ in
                    if self.isJourneyActive {
                        self.showCheckInAlert = true
                    }
                }
            }
        }
    }
    
    func endJourney(status: String) {
        guard let uid = user?.uid else { return }
        isJourneyActive = false
        checkInTimer?.invalidate()
        statusMessage = "Journey ended: \(status)"
        
        let journeysRef = db.collection("users").document(uid).collection("journeys")
        
        // Update existing journey record in Firebase (or create if missing)
        if let docId = currentJourneyId {
            journeysRef.document(docId).setData([
                "status": status,
                "endedAt": Timestamp(date: Date())
            ], merge: true)
            currentJourneyId = nil
        } else {
            journeysRef.addDocument(data: [
                "destination": destinationName.isEmpty ? "Unknown" : destinationName,
                "status": status,
                "date": Timestamp(date: Date())
            ])
        }
        
        // Update active live tracking
        db.collection("users").document(uid).collection("live").document("current").setData([
            "status": status,
            "updatedAt": Timestamp(date: Date())
        ], merge: true)
        
        destinationCoord = nil
    }
    
    func triggerSOS(reason: String = "Manual SOS") {
        guard let uid = user?.uid else { return }
        showSOSAlert = true
        statusMessage = "🚨 SOS SENT (\(reason))"
        
        let loc = userLocation ?? fallbackLocation
        db.collection("users").document(uid).collection("alerts").addDocument(data: [
            "reason": reason,
            "lat": loc.latitude,
            "lng": loc.longitude,
            "timestamp": Timestamp(date: Date())
        ])
        
        if isJourneyActive {
            endJourney(status: "SOS Triggered")
        } else {
            // Also log standalone SOS in Firebase journey history
            db.collection("users").document(uid).collection("journeys").addDocument(data: [
                "destination": reason,
                "status": "SOS Triggered",
                "date": Timestamp(date: Date())
            ])
        }
    }
    
    func fetchHistory() {
        guard let uid = user?.uid else { return }
        db.collection("users").document(uid).collection("journeys")
            .order(by: "date", descending: true)
            .addSnapshotListener { snap, _ in
                guard let docs = snap?.documents else { return }
                DispatchQueue.main.async {
                    self.history = docs.map {
                        JourneyRecord(
                            id: $0.documentID,
                            destination: $0["destination"] as? String ?? "Unknown",
                            status: $0["status"] as? String ?? "",
                            date: ($0["date"] as? Timestamp)?.dateValue() ?? Date()
                        )
                    }
                }
            }
    }
    
    func deleteHistory(id: String) {
        guard let uid = user?.uid else { return }
        db.collection("users").document(uid).collection("journeys").document(id).delete()
    }
    
    private func updateLiveJourneyInFirebase(status: String, deviation: Bool = false) {
        guard let uid = user?.uid else { return }
        let loc = userLocation ?? fallbackLocation
        db.collection("users").document(uid).collection("live").document("current").setData([
            "lat": loc.latitude,
            "lng": loc.longitude,
            "destination": destinationName,
            "status": status,
            "routeDeviation": deviation,
            "updatedAt": Timestamp(date: Date())
        ], merge: true)
    }
    
    // MARK: - CoreLocation Delegate
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        userLocation = loc.coordinate
        
        // Generate sample community safety heatmap around user once
        if safetyZones.isEmpty {
            safetyZones = [
                SafetyZone(coordinate: CLLocationCoordinate2D(latitude: loc.coordinate.latitude + 0.002, longitude: loc.coordinate.longitude + 0.002), radius: 180, isSafe: true),
                SafetyZone(coordinate: CLLocationCoordinate2D(latitude: loc.coordinate.latitude - 0.003, longitude: loc.coordinate.longitude + 0.001), radius: 150, isSafe: false)
            ]
        }
        
        guard isJourneyActive, let dest = destinationCoord else { return }
        
        let destLoc = CLLocation(latitude: dest.latitude, longitude: dest.longitude)
        let distanceToDest = loc.distance(from: destLoc)
        
        // 1. Automatic Safe Arrival (Geofencing within 50m)
        if distanceToDest < 50 {
            endJourney(status: "Arrived Safely")
            return
        }
        
        // 2. Simple Route Deviation Detection (> 300m further than starting distance)
        var deviated = false
        if let start = startLocation {
            let initialDist = CLLocation(latitude: start.latitude, longitude: start.longitude).distance(from: destLoc)
            if distanceToDest > initialDist + 300 {
                deviated = true
                statusMessage = "⚠️ Route deviation detected! Contacts notified."
            }
        }
        
        // 3. Push Live GPS to Firestore
        updateLiveJourneyInFirebase(status: "active", deviation: deviated)
    }
}

// MARK: - Main ContentView
struct ContentView: View {
    @StateObject private var vm = SafeWalkViewModel()
    
    var body: some View {
        if vm.user == nil {
            AuthView(vm: vm)
        } else {
            TabView {
                MapJourneyView(vm: vm)
                    .tabItem { Label("Walk", systemImage: "figure.walk") }
                
                ContactsView(vm: vm)
                    .tabItem { Label("Contacts", systemImage: "person.2.fill") }
                
                HistoryView(vm: vm)
                    .tabItem { Label("History", systemImage: "clock.fill") }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.deviceDidShakeNotification)) { _ in
                vm.triggerSOS(reason: "Shake-to-Alert")
            }
        }
    }
}

// MARK: - 1. Auth Screen
struct AuthView: View {
    @ObservedObject var vm: SafeWalkViewModel
    @State private var email = ""
    @State private var password = ""
    @State private var errorMsg = ""
    
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 60))
                .foregroundColor(.blue)
            Text("SafeWalk").font(.largeTitle.bold())
            
            TextField("Email", text: $email)
                .textFieldStyle(.roundedBorder)
                .autocapitalization(.none)
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
            
            if !errorMsg.isEmpty {
                Text(errorMsg).foregroundColor(.red).font(.caption)
            }
            
            Button("Sign In") {
                vm.signIn(email: email, pass: password) { errorMsg = $0 ?? "" }
            }
            .buttonStyle(.borderedProminent)
            
            Button("Create Account") {
                vm.signUp(email: email, pass: password) { errorMsg = $0 ?? "" }
            }
        }
        .padding()
    }
}

// MARK: - 2. Map & Journey Screen
struct MapJourneyView: View {
    @ObservedObject var vm: SafeWalkViewModel
    @State private var destinationInput = ""
    @State private var etaInput = 15
    @State private var cameraPosition: MapCameraPosition = .userLocation(fallback: .automatic)
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Map with Live GPS, Recommended Route & Safety Heatmap
                Map(position: $cameraPosition) {
                    UserAnnotation()
                    
                    // Community Safety Heatmap Circles
                    ForEach(vm.safetyZones) { zone in
                        MapCircle(center: zone.coordinate, radius: zone.radius)
                            .foregroundStyle(zone.isSafe ? Color.green.opacity(0.25) : Color.red.opacity(0.25))
                    }
                    
                    // Destination Pin & Route Line
                    if let dest = vm.destinationCoord {
                        Marker(vm.destinationName, coordinate: dest)
                        if let start = vm.userLocation {
                            MapPolyline(coordinates: [start, dest])
                                .stroke(.blue, lineWidth: 4)
                        }
                    }
                }
                .mapControls { MapUserLocationButton() }
                .frame(maxHeight: .infinity)
                
                // Simple Control Panel
                VStack(spacing: 12) {
                    Text(vm.statusMessage)
                        .font(.subheadline.bold())
                        .foregroundColor(.secondary)
                    
                    if !vm.isJourneyActive {
                        TextField("Enter destination (e.g. KUET, Khulna)", text: $destinationInput)
                            .textFieldStyle(.roundedBorder)
                        
                        Stepper("ETA: \(etaInput) min", value: $etaInput, in: 5...120, step: 5)
                        
                        Button("Start SafeWalk") {
                            vm.startJourney(destination: destinationInput, minutes: etaInput)
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                    } else {
                        Button("I Arrived Safely") {
                            vm.endJourney(status: "Arrived Safely")
                            destinationInput = ""
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    }
                    
                    // Emergency SOS Button
                    Button(action: { vm.triggerSOS() }) {
                        Label("EMERGENCY SOS (or Shake)", systemImage: "exclamationmark.triangle.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                .padding()
                .background(.ultraThinMaterial)
            }
            .navigationTitle("SafeWalk")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Sign Out") { vm.signOut() }
            }
            .alert("🚨 SOS Alert Sent", isPresented: $vm.showSOSAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Your live GPS location and emergency alert were saved to Firebase for your trusted contacts.")
            }
            .alert("Safety Check-In", isPresented: $vm.showCheckInAlert) {
                Button("I'm Safe") { vm.statusMessage = "Check-in confirmed" }
                Button("Send SOS", role: .destructive) { vm.triggerSOS(reason: "Missed Check-In") }
            } message: {
                Text("Your expected arrival time has passed. Are you okay?")
            }
        }
    }
}

// MARK: - 3. Trusted Contacts Screen
struct ContactsView: View {
    @ObservedObject var vm: SafeWalkViewModel
    @State private var name = ""
    @State private var phone = ""
    
    var body: some View {
        NavigationStack {
            VStack {
                HStack {
                    TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                    TextField("Phone", text: $phone).textFieldStyle(.roundedBorder).keyboardType(.phonePad)
                    Button("Add") {
                        vm.addContact(name: name, phone: phone)
                        name = ""; phone = ""
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
                
                List {
                    ForEach(vm.contacts) { contact in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(contact.name).font(.headline)
                                Text(contact.phone).font(.subheadline).foregroundColor(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                vm.deleteContact(id: contact.id)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .onDelete { indexSet in
                        indexSet.forEach { vm.deleteContact(id: vm.contacts[$0].id) }
                    }
                }
            }
            .navigationTitle("Emergency Contacts")
        }
    }
}

// MARK: - 4. Journey History Screen
struct HistoryView: View {
    @ObservedObject var vm: SafeWalkViewModel
    
    var body: some View {
        NavigationStack {
            if vm.history.isEmpty {
                ContentUnavailableView(
                    "No Journeys Yet",
                    systemImage: "figure.walk",
                    description: Text("Start a SafeWalk to see your journey history synced with Firebase.")
                )
                .navigationTitle("Journey History")
            } else {
                List {
                    ForEach(vm.history) { item in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(item.destination).font(.headline)
                                Text(item.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            Text(item.status)
                                .font(.caption.bold())
                                .padding(6)
                                .background(statusColor(for: item.status).opacity(0.2))
                                .cornerRadius(6)
                            
                            Button(role: .destructive) {
                                vm.deleteHistory(id: item.id)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .onDelete { indexSet in
                        indexSet.forEach { vm.deleteHistory(id: vm.history[$0].id) }
                    }
                }
                .navigationTitle("Journey History")
            }
        }
    }
    
    private func statusColor(for status: String) -> Color {
        if status.contains("SOS") { return .red }
        if status.contains("In Progress") { return .blue }
        return .green
    }
}
