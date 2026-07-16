# Stage 1: Build the application
FROM eclipse-temurin:21-jdk-jammy AS build
WORKDIR /app

# Copy gradle execution assets first to leverage Docker layer caching
COPY gradle/ gradle/
COPY gradlew build.gradle settings.gradle ./

# Ensure wrapper script is executable and download dependencies
RUN chmod +x gradlew && ./gradlew dependencies --no-daemon

# Copy source code and build the application jar
COPY src/ src/
RUN ./gradlew bootJar --no-daemon || ./gradlew jar --no-daemon

# Stage 2: Create the runtime production image
FROM eclipse-temurin:21-jre-jammy
WORKDIR /app

# Copy the compiled jar from the build stage
COPY --from=build /app/build/libs/*.jar app.jar

# Expose your application port (change 8080 if your app uses a different port)
EXPOSE 8080

# Execute the application
ENTRYPOINT ["java", "-jar", "app.jar"]
