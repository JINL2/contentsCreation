FROM n8nio/n8n:latest

# Switch to root to install system packages
USER root

# Install FFmpeg for podcast generation
RUN apk add --no-cache ffmpeg

# Switch back to node user for security
USER node

# Start n8n
CMD ["n8n"]
